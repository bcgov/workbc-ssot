SSoT
====

This is the WorkBC Single Source of Truth (SSoT) API service.

[![Lifecycle:Experimental](https://img.shields.io/badge/Lifecycle-Experimental-339999)](https://github.com/bcgov/workbc-ssot)

## Architecture
- [PostgREST](https://postgrest.org/en/stable/) provides an automatically-generated CRUD API on top of a PostgreSQL database
- An [OpenAPI / Swagger 2.0](https://swagger.io/resources/open-api/) specification and Web interface are also provided
- The public API role is read-only. The `ssot_lmmu` role has explicit upload
  privileges, including the transactional upload RPCs below.

## Development
- Start the containers: `docker-compose build && docker-compose up`
- Open http://localhost:8080 to access the OpenAPI / Swagger Web interface
- Invoke PostgREST API directly via http://localhost:3000
- Open the PostgreSQL `ssot` database directly via `postgresql://workbc:workbc@localhost/ssot`
- Backup:
```bash
docker-compose exec -T postgres psql --username workbc ssot < ssot-grants.sql \
&& docker-compose exec -T postgres pg_dump --clean --username workbc ssot | gzip > ssot-full.sql.gz \
&& gunzip -k -c ssot-full.sql.gz > ssot-full.sql
```
- Restore:
```bash
docker-compose exec -T postgres psql --username workbc ssot < ssot-reset.sql \
&& gunzip -k -c ssot-full.sql.gz | docker-compose exec -T postgres psql --username workbc ssot \
&& docker-compose kill -s SIGUSR1 ssot
```

## Data ingestion
Please refer to [migration/README.md](migration#readme).

## Atomic client uploads

[`postgres-init/init.sql`](./postgres-init/init.sql) installs two PostgREST RPCs.
Both use **SECURITY INVOKER**, retain the caller's table permissions, and grant
execution only to `ssot_lmmu`, not PUBLIC or `ssot_readonly`.

```http
POST /rpc/apply_ssot_upload
Content-Type: application/json

{
  "upload": {
    "datasets": [{
      "endpoint": "skills",
      "rows": [{
        "noc": "00018",
        "skills_competencies": "Active Learning",
        "importance": 4,
        "importance_description": "Important",
        "proficiency": 3,
        "proficiency_description": "High proficiency"
      }],
      "source": {
        "endpoint": "skills",
        "period": "2026-01-01T08:00:00Z",
        "date": "2026-12-21T08:00:00Z",
        "filename": "Skills.xlsx",
        "sheet": "Sheet 1",
        "range": "A2:G2",
        "label": "Skills"
      }
    }]
  }
}
```

The function validates all input, locks affected tables in sorted order and
updates every dataset and source record in one request transaction. Readers
continue to see committed data. Other writers wait; lock waits are limited to
10 seconds. Only the fixed upload endpoint allowlist is accepted. Snapshot tables
are replaced, while monthly updates upsert one complete `(year, month)` record
without changing other months. Rows are converted to their PostgreSQL table
types, missing/unknown columns and empty datasets are rejected, and any error rolls back
the entire upload. The response is `{"applied":true}`.

A client should always follow with `POST /rpc/assess_ssot_upload`, using the **same body**.
This STABLE function performs no writes and compares typed row multisets
(including duplicate counts) and source metadata in one read snapshot:

```json
{
  "matches": true,
  "datasets": [
    {"endpoint": "skills", "rows_match": true, "source_matches": true}
  ]
}
```

No upload-ID table or automatic write retries are used. A matching assessment
reports current state, not which request committed. After an uncertain write,
another upload may intervene or the first transaction may still be running.
A client should report unconfirmed outcomes and require administrator investigation
before resubmission. Client log updates and repository queueing are not part of
this database transaction.

For an existing database, install **only** the RPC section (not the role creation,
database reset, or existing event trigger):

```bash
sed -n '/^-- Upload RPCs/,/^-- This event trigger/{ /^-- This event trigger/!p; }' \
  postgres-init/init.sql |
  docker compose exec -T postgres psql -v ON_ERROR_STOP=1 --single-transaction \
    --username workbc --dbname ssot
docker compose exec -T postgres psql --username workbc --dbname ssot \
  -c "NOTIFY pgrst, 'reload schema';"
```

Install before deploying a client that uses these RPCs. Restoring an older snapshot that
recreates the public schema removes the functions; reinstall afterwards. Future
database dumps include them. Configure a suitable PostgreSQL statement timeout
and HTTP request-size/time limits for large uploads.

### RPC failure tests

Run on an **empty disposable database**, never the live SSoT. The cluster must
already contain the SSoT roles:

```bash
docker compose exec -T postgres createdb --username workbc ssot_upload_test
sed -n '/^-- Upload RPCs/,/^-- This event trigger/{ /^-- This event trigger/!p; }' \
  postgres-init/init.sql |
  docker compose exec -T postgres psql -v ON_ERROR_STOP=1 \
    --username workbc --dbname ssot_upload_test
docker compose exec -T postgres psql -v ON_ERROR_STOP=1 \
  --username workbc --dbname ssot_upload_test < postgres-init/tests/upload.sql
docker compose exec -T postgres dropdb --username workbc ssot_upload_test
```

Tests check real database state after denied reads/inserts/source updates,
late source failure, cancellation, invalid input, repeated writes, duplicate-count
and provenance mismatches, monthly isolation and a 17,640-row upload. Fixtures and
their grants roll back at the end.

## Updating SSoT for WorkBC
- Update the dataset as described in the "Data ingestion" section.
- Export the full dataset:
```
docker-compose exec -T postgres pg_dump --clean --username workbc ssot | gzip > ssot-full.sql.gz
```
- Open the Restore page on the desired WorkBC client deployment `/admin/config/development/backup_migrate/restore` then select **Restore To > SSoT Database** and upload the file `ssot-full.sql.gz`.
- Repeat the procedure above with the file `ssot-refresh.sql` which is included in this repo.

## Triggering a data sheet rebuild
Using the [GitHub workflow dispatch API](https://docs.github.com/en/rest/actions/workflows#create-a-workflow-dispatch-event), a rebuild can be triggered for an uploaded XLSX workbook. Commit the workbook before dispatching; send its Git blob SHA and dataset metadata as workflow inputs. The workflow updates `migration/load/sources.csv` before ingestion. The existing repository dispatch trigger remains supported.

The following steps are carried out by the rebuild:
- Checkout the target branch of this repo
- Spin up a running version of the SSOT database using `docker-compose` and restore the current snapshot
- Verify the uploaded workbook SHA and register its source metadata from the dispatch payload
- Run `php migration/src/ssot_ingest.php --file "Workbook.xlsx"` to convert and load all datasets registered for that workbook, followed by source metadata
- Preserve unrelated datasets and other monthly periods
- Export a snapshot of the running database after update into `ssot-full.sql` and `ssot-full.sql.gz`
- Commit metadata, generated CSVs and snapshots together; push without force
- Publish a per-run artifact identifying the pushed commit, or indicating that there were no changes

The dataset inventory and public provenance remain in
[`migration/load/sources.csv`](./migration/load/sources.csv). Conversion recipes
are maintained separately in [`migration/conversion.json`](./migration/conversion.json).
See the [ingestion guide](./migration/README.md) for the architecture and a
worked example of adding a new dataset without changing the driver.

```bash
curl -L \
  -X POST \
  -H "Accept: application/vnd.github+json" \
  -H "Authorization: Bearer <YOUR-TOKEN>" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  https://api.github.com/repos/OWNER/REPO/dispatches \
  -d '{"event_type":"ssot_update","client_payload":{
    "branch": "Branch where rebuild should happen",
    "filename": "Filename of the existing data sheet in migration/data",
    "workbook_sha": "Git blob SHA returned by the workbook upload",
    "year": 2026,
    "month": 1,
    "date": "2026/08/05 08:00",
    "notes": "Commit message to update files into GitHub",
    "metadata": {
      "label": "B.C. Labour Market Outlook",
      "author": null,
      "datasets": [
        {"endpoint": "industry_outlook", "sheet": "Sheet1", "range": "A3:H20", "match": "endpoint"}
      ]
    }
  }}'
```
