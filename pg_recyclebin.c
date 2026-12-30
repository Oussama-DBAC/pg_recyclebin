#include "postgres.h"

#include "access/relation.h"
#include "catalog/namespace.h"
#include "catalog/pg_class.h"
#include "executor/spi.h"
#include "fmgr.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "nodes/parsenodes.h"
#include "tcop/cmdtag.h"
#include "tcop/utility.h"
#include "utils/acl.h"
#include "utils/builtins.h"
#include "utils/guc.h"
#include "utils/lsyscache.h"
#include "utils/rel.h"
#include "utils/timestamp.h"

PG_MODULE_MAGIC;

static ProcessUtility_hook_type prev_ProcessUtility = NULL;
static bool recyclebin_enabled = true;

void _PG_init(void);
void _PG_fini(void);

static void recyclebin_ProcessUtility(PlannedStmt *pstmt,
                                      const char *queryString,
                                      bool readOnlyTree,
                                      ProcessUtilityContext context,
                                      ParamListInfo params,
                                      QueryEnvironment *queryEnv,
                                      DestReceiver *dest,
                                      QueryCompletion *qc);

void
_PG_init(void)
{
    DefineCustomBoolVariable("pg_recyclebin.enabled",
                             "Enable intercepting DROP TABLE into the recyclebin schema.",
                             NULL,
                             &recyclebin_enabled,
                             true,
                             PGC_USERSET,
                             0,
                             NULL,
                             NULL,
                             NULL);

    prev_ProcessUtility = ProcessUtility_hook;
    ProcessUtility_hook = recyclebin_ProcessUtility;
}

void
_PG_fini(void)
{
    ProcessUtility_hook = prev_ProcessUtility;
}

static void
move_table_to_recyclebin(Oid relid, const char *orig_schema, const char *orig_name, const char *owner_name)
{
    char       *bin_name;
    StringInfoData sql;
    Oid         argtypes[4] = {TEXTOID, TEXTOID, TEXTOID, NAMEOID};
    Datum       values[4];
    int         ret;
    bool        saved_enabled = recyclebin_enabled;

    bin_name = psprintf("bin$%u_%lld", relid, (long long) GetCurrentTimestamp());
    recyclebin_enabled = false;

    PG_TRY();
    {
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "pg_recyclebin: SPI_connect failed");

        initStringInfo(&sql);
        appendStringInfo(&sql, "ALTER TABLE %s.%s SET SCHEMA recyclebin",
                         quote_identifier(orig_schema),
                         quote_identifier(orig_name));
        ret = SPI_execute(sql.data, false, 0);
        if (ret != SPI_OK_UTILITY)
            elog(ERROR, "pg_recyclebin: failed to move table to recyclebin schema (code %d)", ret);
        pfree(sql.data);

        initStringInfo(&sql);
        appendStringInfo(&sql, "ALTER TABLE recyclebin.%s RENAME TO %s",
                         quote_identifier(orig_name),
                         quote_identifier(bin_name));
        ret = SPI_execute(sql.data, false, 0);
        if (ret != SPI_OK_UTILITY)
            elog(ERROR, "pg_recyclebin: failed to rename table in recyclebin schema (code %d)", ret);
        pfree(sql.data);

        values[0] = CStringGetTextDatum(bin_name);
        values[1] = CStringGetTextDatum(orig_schema);
        values[2] = CStringGetTextDatum(orig_name);
        values[3] = DirectFunctionCall1(namein, CStringGetDatum(owner_name));

        ret = SPI_execute_with_args(
            "INSERT INTO recyclebin.objects (bin_name, orig_schema, orig_name, obj_type, owner) "
            "VALUES ($1, $2, $3, 'TABLE', $4)",
            4, argtypes, values, NULL, false, 0);
        if (ret != SPI_OK_INSERT)
            elog(ERROR, "pg_recyclebin: failed to insert metadata into recyclebin.objects (code %d)", ret);

        SPI_finish();
    }
    PG_CATCH();
    {
        recyclebin_enabled = saved_enabled;
        PG_RE_THROW();
    }
    PG_END_TRY();

    recyclebin_enabled = saved_enabled;

    ereport(NOTICE,
            (errmsg("table \"%s.%s\" moved to recyclebin as \"%s\"",
                    orig_schema, orig_name, bin_name)));

    pfree(bin_name);
}

static void
recyclebin_ProcessUtility(PlannedStmt *pstmt,
                          const char *queryString,
                          bool readOnlyTree,
                          ProcessUtilityContext context,
                          ParamListInfo params,
                          QueryEnvironment *queryEnv,
                          DestReceiver *dest,
                          QueryCompletion *qc)
{
    Node *parsetree = pstmt->utilityStmt;

    if (recyclebin_enabled && IsA(parsetree, DropStmt))
    {
        DropStmt *stmt = (DropStmt *) parsetree;

        if (stmt->removeType == OBJECT_TABLE)
        {
            Oid rb_nsp = get_namespace_oid("recyclebin", true);

            if (OidIsValid(rb_nsp) && OidIsValid(get_relname_relid("objects", rb_nsp)))
            {
                ListCell *cell;
                bool      all_intercepted = true;

                foreach(cell, stmt->objects)
                {
                    List     *names = castNode(List, lfirst(cell));
                    RangeVar *rv = makeRangeVarFromNameList(names);
                    Oid       relid = RangeVarGetRelid(rv, AccessExclusiveLock, stmt->missing_ok);
                    Relation  rel;
                    char      relpersistence;
                    char      relkind;
                    Oid       relnsp;

                    if (!OidIsValid(relid))
                        continue;

                    rel = relation_open(relid, NoLock);
                    relpersistence = rel->rd_rel->relpersistence;
                    relkind = rel->rd_rel->relkind;
                    relnsp = rel->rd_rel->relnamespace;
                    relation_close(rel, NoLock);

                    if (relpersistence == RELPERSISTENCE_TEMP ||
                        relnsp == rb_nsp ||
                        (relkind != RELKIND_RELATION && relkind != RELKIND_PARTITIONED_TABLE))
                    {
                        all_intercepted = false;
                        break;
                    }
                }

                if (all_intercepted)
                {
                    foreach(cell, stmt->objects)
                    {
                        List     *names = castNode(List, lfirst(cell));
                        RangeVar *rv = makeRangeVarFromNameList(names);
                        Oid       relid = RangeVarGetRelid(rv, AccessExclusiveLock, stmt->missing_ok);
                        Relation  rel;
                        char     *orig_schema;
                        char     *orig_name;
                        char     *owner_name;

                        if (!OidIsValid(relid))
                        {
                            ereport(NOTICE,
                                    (errmsg("table \"%s\" does not exist, skipping", rv->relname)));
                            continue;
                        }

                        rel = relation_open(relid, NoLock);

                        if (!object_ownercheck(RelationRelationId, relid, GetUserId()))
                        {
                            char *rname = pstrdup(RelationGetRelationName(rel));
                            char  rkind = rel->rd_rel->relkind;
                            relation_close(rel, NoLock);
                            aclcheck_error(ACLCHECK_NOT_OWNER, get_relkind_objtype(rkind), rname);
                        }

                        orig_schema = get_namespace_name(rel->rd_rel->relnamespace);
                        orig_name = pstrdup(RelationGetRelationName(rel));
                        owner_name = GetUserNameFromId(rel->rd_rel->relowner, false);

                        relation_close(rel, NoLock);

                        move_table_to_recyclebin(relid, orig_schema, orig_name, owner_name);

                        pfree(orig_schema);
                        pfree(orig_name);
                        pfree(owner_name);
                    }

                    if (qc)
                        SetQueryCompletion(qc, CMDTAG_DROP_TABLE, 0);

                    return;
                }
            }
        }
    }

    if (prev_ProcessUtility)
        prev_ProcessUtility(pstmt, queryString, readOnlyTree, context,
                            params, queryEnv, dest, qc);
    else
        standard_ProcessUtility(pstmt, queryString, readOnlyTree, context,
                                params, queryEnv, dest, qc);
}
