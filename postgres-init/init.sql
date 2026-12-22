CREATE ROLE ssot_readonly NOLOGIN;
GRANT CONNECT ON DATABASE ssot TO ssot_readonly;
GRANT USAGE ON SCHEMA public TO ssot_readonly;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO ssot_readonly;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO ssot_readonly;

CREATE ROLE ssot_lmmu LOGIN PASSWORD 'ssot_lmmu';
GRANT CONNECT ON DATABASE ssot TO ssot_lmmu;
GRANT USAGE ON SCHEMA public TO ssot_lmmu;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO ssot_lmmu;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO ssot_lmmu;

-- https://postgrest.org/en/stable/schema_cache.html#schema-reloading
-- Create an event trigger function
CREATE OR REPLACE FUNCTION public.pgrst_watch()
RETURNS event_trigger
LANGUAGE plpgsql
AS $$
BEGIN
  NOTIFY pgrst, 'reload schema';
END;
$$;

-- Data normalization functions
CREATE OR REPLACE FUNCTION normalize_region_name(
  p_region text
)
RETURNS text
LANGUAGE plpgsql
AS $$
BEGIN
    CASE p_region
        WHEN 'British Columbia' THEN RETURN 'british_columbia';
        WHEN 'Cariboo' THEN RETURN 'cariboo';
        WHEN 'Kootenay' THEN RETURN 'kootenay';
        WHEN 'Northeast' THEN RETURN 'northeast';
        WHEN 'Mainland/Southwest' THEN RETURN 'mainland_southwest';
		WHEN 'Lower Mainland Southwest' THEN RETURN 'mainland_southwest';
        WHEN 'Thompson-Okanagan' THEN RETURN 'thompson_okanagan';
        WHEN 'Thompson Okanagan' THEN RETURN 'thompson_okanagan';
        WHEN 'Vancouver Island/Coast' THEN RETURN 'vancouver_island_coast';
        WHEN 'Vancouver Island And Coast' THEN RETURN 'vancouver_island_coast';
        WHEN 'North Coast and Nechako' THEN RETURN 'north_coast_nechako';
        WHEN 'North Coast And Nechako' THEN RETURN 'north_coast_nechako';
        ELSE RAISE EXCEPTION 'Unknown region: %', p_region;
    END CASE;
END;
$$;

CREATE OR REPLACE FUNCTION normalize_industry_name(
	p_industry text,
	p_exceptions text[] DEFAULT '{}'
)
RETURNS text
LANGUAGE plpgsql
AS $$
DECLARE
    v_key text;
	v_exc text;
BEGIN
    FOREACH v_exc IN ARRAY p_exceptions LOOP
        IF p_industry IS NOT DISTINCT FROM v_exc THEN
            RETURN p_industry;
        END IF;
    END LOOP;

    SELECT i.key INTO v_key
    FROM industries i
    WHERE regexp_replace(i.name, 'with|and|,|\s*', '', 'gi') ILIKE
          regexp_replace(p_industry, 'with|and|,|\s*', '', 'gi');

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Unknown industry: %', p_industry;
    END IF;

    RETURN v_key;
END;
$$;

-- Assertion functions for data migration purposes
CREATE OR REPLACE FUNCTION public.assert_empty(
    p_query text,
    p_params text[] DEFAULT '{}',
    p_message text DEFAULT 'Assertion failed: Found matching rows'
)
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    has_rows boolean;
BEGIN
    EXECUTE format('SELECT EXISTS(%s)', p_query)
		INTO has_rows
		USING p_params;
    IF has_rows THEN
        RAISE EXCEPTION '%', p_message;
    END IF;
END;
$$;

-- Upload RPCs are installed before datasets exist; table types are resolved at runtime.
CREATE OR REPLACE FUNCTION public.assess_ssot_upload(upload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $$
DECLARE
    dataset jsonb;
    endpoint text;
    source record;
    columns text[];
    predicate text;
    data_matches boolean;
    source_matches boolean;
    results jsonb := '[]'::jsonb;
BEGIN
    IF jsonb_typeof(upload) IS DISTINCT FROM 'object'
       OR jsonb_typeof(upload->'datasets') IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'Upload must contain a datasets array.' USING ERRCODE = '22023';
    END IF;
    IF jsonb_array_length(upload->'datasets') = 0
       OR EXISTS (SELECT FROM jsonb_object_keys(upload) k WHERE k <> 'datasets') THEN
        RAISE EXCEPTION 'Upload must contain only a nonempty datasets array.' USING ERRCODE = '22023';
    END IF;
    IF (SELECT count(*) <> count(DISTINCT d->>'endpoint') FROM jsonb_array_elements(upload->'datasets') d) THEN
        RAISE EXCEPTION 'Duplicate or missing dataset endpoint.' USING ERRCODE = '22023';
    END IF;
    FOR dataset IN SELECT value FROM jsonb_array_elements(upload->'datasets') LOOP
        endpoint := dataset->>'endpoint';
        IF endpoint IS NULL OR endpoint <> ALL (ARRAY[
            'monthly_labour_market_updates', 'industry_outlook',
            'labour_force_survey_industry', 'labour_force_survey_regional_employment',
            'labour_force_survey_regional_industry_region', 'labour_force_survey_regional_industry_province',
            'career_provincial', 'career_regional', 'career_transition_opportunities',
            'high_opportunity_occupations', 'openings_careers', 'openings_industry',
            'regional_labour_market_outlook', 'regional_top_occupations', 'skills', 'wages'
        ]) THEN
            RAISE EXCEPTION 'Unsupported upload endpoint: %.', endpoint USING ERRCODE = '22023';
        END IF;
        IF jsonb_typeof(dataset) IS DISTINCT FROM 'object'
           OR jsonb_typeof(dataset->'rows') IS DISTINCT FROM 'array'
           OR jsonb_typeof(dataset->'source') IS DISTINCT FROM 'object' THEN
            RAISE EXCEPTION 'Dataset % requires rows and source metadata.', endpoint USING ERRCODE = '22023';
        END IF;
        IF jsonb_array_length(dataset->'rows') = 0
           OR EXISTS (SELECT FROM jsonb_object_keys(dataset) k WHERE k NOT IN ('endpoint', 'rows', 'source')) THEN
            RAISE EXCEPTION 'Dataset % requires nonempty rows and no unknown properties.', endpoint USING ERRCODE = '22023';
        END IF;
        IF EXISTS (SELECT FROM jsonb_array_elements(dataset->'rows') r WHERE jsonb_typeof(r) <> 'object') THEN
            RAISE EXCEPTION 'Dataset % contains a non-object row.', endpoint USING ERRCODE = '22023';
        END IF;
        SELECT array_agg(a.attname::text) INTO columns
        FROM pg_attribute a
        WHERE a.attrelid = to_regclass(format('public.%I', endpoint))
          AND a.attnum > 0 AND NOT a.attisdropped;
        IF columns IS NULL OR EXISTS (
            SELECT FROM jsonb_array_elements(dataset->'rows') r WHERE NOT r ?& columns
        ) OR EXISTS (
            SELECT FROM jsonb_array_elements(dataset->'rows') r,
                        LATERAL jsonb_each(r) f
            WHERE NOT f.key = ANY(columns) OR jsonb_typeof(f.value) IN ('array', 'object')
        ) THEN
            RAISE EXCEPTION 'Dataset % contains missing/unknown columns or invalid values.', endpoint USING ERRCODE = '22023';
        END IF;
        IF EXISTS (
            SELECT FROM jsonb_object_keys(dataset->'source') k
            WHERE k NOT IN ('endpoint', 'period', 'date', 'filename', 'sheet', 'range', 'label', 'author')
        ) THEN
            RAISE EXCEPTION 'Dataset % contains unknown source properties.', endpoint USING ERRCODE = '22023';
        END IF;
        SELECT * INTO source FROM jsonb_to_record(dataset->'source') AS s(
            endpoint text, period timestamptz, date timestamptz, filename text,
            sheet text, range text, label text, author text
        );
        IF source.endpoint IS DISTINCT FROM endpoint OR source.period IS NULL OR source.date IS NULL
           OR coalesce(source.filename, '') = '' OR coalesce(source.sheet, '') = ''
           OR (endpoint <> 'monthly_labour_market_updates' AND coalesce(source.range, '') = '') THEN
            RAISE EXCEPTION 'Dataset % has incomplete source metadata.', endpoint USING ERRCODE = '22023';
        END IF;
        predicate := 'TRUE';
        IF endpoint = 'monthly_labour_market_updates' THEN
            IF jsonb_array_length(dataset->'rows') <> 1
               OR (dataset->'rows'->0->>'year')::integer IS DISTINCT FROM extract(year FROM source.period AT TIME ZONE 'America/Vancouver')::integer
               OR (dataset->'rows'->0->>'month')::integer IS DISTINCT FROM extract(month FROM source.period AT TIME ZONE 'America/Vancouver')::integer THEN
                RAISE EXCEPTION 'Monthly upload must contain one row matching its source period.' USING ERRCODE = '22023';
            END IF;
            predicate := format('year = %s AND month = %s',
                (dataset->'rows'->0->>'year')::integer, (dataset->'rows'->0->>'month')::integer);
        END IF;
        -- EXCEPT ALL compares typed rows, ignoring order but preserving duplicate counts.
        EXECUTE format(
            'WITH expected AS (SELECT * FROM jsonb_populate_recordset(NULL::public.%1$I, $1)),
                  actual AS (SELECT * FROM public.%1$I WHERE %2$s)
             SELECT NOT EXISTS (
                 (SELECT * FROM expected EXCEPT ALL SELECT * FROM actual)
                 UNION ALL
                 (SELECT * FROM actual EXCEPT ALL SELECT * FROM expected)
             )', endpoint, predicate)
            INTO data_matches USING dataset->'rows';
        EXECUTE
            'SELECT count(*) = 1 AND coalesce(bool_and(
                ROW(period, date, filename, sheet, range, label)
                IS NOT DISTINCT FROM ROW($2, $3, $4, $5, $6, $7)
                AND (NOT $10 OR author IS NOT DISTINCT FROM $8)), FALSE)
             FROM public.sources WHERE endpoint = $1 AND ($9 OR period = $2)'
            INTO source_matches USING endpoint, source.period, source.date, source.filename,
                source.sheet, source.range, source.label, source.author,
                endpoint <> 'monthly_labour_market_updates', dataset->'source' ? 'author';
        results := results || jsonb_build_array(jsonb_build_object(
            'endpoint', endpoint, 'rows_match', data_matches, 'source_matches', source_matches
        ));
    END LOOP;
    RETURN jsonb_build_object('matches', NOT EXISTS (
        SELECT FROM jsonb_array_elements(results) r
        WHERE NOT (r->>'rows_match')::boolean OR NOT (r->>'source_matches')::boolean
    ), 'datasets', results);
END;
$$;

CREATE OR REPLACE FUNCTION public.apply_ssot_upload(upload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY INVOKER
SET search_path = pg_catalog, public
SET lock_timeout = '10s'
AS $$
DECLARE
    dataset jsonb;
    endpoint text;
    column_list text;
    assignments text;
    source record;
    affected integer;
BEGIN
    -- Validate every dataset, including types and read access, before touching data.
    PERFORM public.assess_ssot_upload(upload);
    -- Lock in a consistent order, including against ordinary CRUD writers.
    FOR endpoint IN SELECT d->>'endpoint' FROM jsonb_array_elements(upload->'datasets') d ORDER BY 1 LOOP
        EXECUTE format('LOCK TABLE public.%I IN EXCLUSIVE MODE', endpoint);
    END LOOP;
    LOCK TABLE public.sources IN EXCLUSIVE MODE;
    FOR dataset IN SELECT value FROM jsonb_array_elements(upload->'datasets') LOOP
        endpoint := dataset->>'endpoint';
        SELECT string_agg(format('%I', a.attname), ', ' ORDER BY a.attnum),
               string_agg(format('%1$I = EXCLUDED.%1$I', a.attname), ', ' ORDER BY a.attnum)
                   FILTER (WHERE a.attname NOT IN ('year', 'month'))
        INTO column_list, assignments
        FROM pg_attribute a
        WHERE a.attrelid = to_regclass(format('public.%I', endpoint))
          AND a.attnum > 0 AND NOT a.attisdropped;
        IF endpoint <> 'monthly_labour_market_updates' THEN
            EXECUTE format('DELETE FROM public.%I', endpoint);
        END IF;
        EXECUTE format(
            'INSERT INTO public.%1$I (%2$s)
             SELECT %2$s FROM jsonb_populate_recordset(NULL::public.%1$I, $1) %3$s',
            endpoint, column_list,
            CASE WHEN endpoint = 'monthly_labour_market_updates'
                THEN 'ON CONFLICT (year, month) DO UPDATE SET ' || assignments ELSE '' END)
            USING dataset->'rows';
        SELECT * INTO source FROM jsonb_to_record(dataset->'source') AS s(
            endpoint text, period timestamptz, date timestamptz, filename text,
            sheet text, range text, label text, author text
        );
        EXECUTE
            'UPDATE public.sources SET period=$2, date=$3, filename=$4, sheet=$5, range=$6, label=$7,
                 author=CASE WHEN $10 THEN $8 ELSE author END
             WHERE endpoint=$1 AND ($9 OR period=$2)'
            USING endpoint, source.period, source.date, source.filename, source.sheet, source.range,
                source.label, source.author, endpoint <> 'monthly_labour_market_updates', dataset->'source' ? 'author';
        GET DIAGNOSTICS affected = ROW_COUNT;
        IF affected = 0 THEN
            EXECUTE
                'INSERT INTO public.sources (endpoint,period,date,filename,sheet,range,label,author)
                 VALUES ($1,$2,$3,$4,$5,$6,$7,$8)'
                USING endpoint, source.period, source.date, source.filename, source.sheet, source.range,
                    source.label, source.author;
        END IF;
    END LOOP;
    RETURN jsonb_build_object('applied', TRUE);
END;
$$;

REVOKE ALL ON FUNCTION public.assess_ssot_upload(jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.apply_ssot_upload(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.assess_ssot_upload(jsonb) TO ssot_lmmu;
GRANT EXECUTE ON FUNCTION public.apply_ssot_upload(jsonb) TO ssot_lmmu;

-- This event trigger will fire after every ddl_command_end event
CREATE EVENT TRIGGER pgrst_watch
  ON ddl_command_end
  EXECUTE PROCEDURE public.pgrst_watch();

-- Turn on case-insensitive text extension
CREATE EXTENSION citext;
