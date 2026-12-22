\set ON_ERROR_STOP on
-- Run only against an empty, disposable database with the SSoT roles present.
BEGIN;
CREATE TABLE public.skills (
    noc text, skills_competencies text, importance numeric, importance_description text,
    proficiency numeric, proficiency_description text
);
CREATE TABLE public.monthly_labour_market_updates (
    year integer, month integer CHECK (month BETWEEN 1 AND 12), total_employed integer,
    PRIMARY KEY (year, month)
);
CREATE TABLE public.sources (
    endpoint text, period timestamptz, date timestamptz, filename text, sheet text,
    range text, label text, author text, datapoint text, PRIMARY KEY (endpoint, period)
);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.skills TO ssot_lmmu;
GRANT SELECT, INSERT, UPDATE ON public.monthly_labour_market_updates, public.sources TO ssot_lmmu;
INSERT INTO public.skills (noc, importance) VALUES ('old', 1);
INSERT INTO public.monthly_labour_market_updates VALUES (2025, 1, 10), (2025, 2, 20);
INSERT INTO public.sources (endpoint, period, filename, author) VALUES
    ('skills', '2025-01-01T08:00:00Z', 'old.xlsx', 'Original author'),
    ('monthly_labour_market_updates', '2025-01-01T08:00:00Z', 'monthly.xlsx', NULL);

CREATE TEMP TABLE payload AS SELECT jsonb_build_object('datasets', jsonb_build_array(
    jsonb_build_object('endpoint', 'skills', 'rows', jsonb_build_array(
        jsonb_build_object('noc', '00018', 'importance', 4, 'skills_competencies', NULL,
            'importance_description', NULL, 'proficiency', NULL, 'proficiency_description', NULL),
        jsonb_build_object('noc', '00018', 'importance', 4, 'skills_competencies', NULL,
            'importance_description', NULL, 'proficiency', NULL, 'proficiency_description', NULL)
    ), 'source', jsonb_build_object(
        'endpoint', 'skills', 'period', '2026-01-01T08:00:00Z', 'date', '2026-01-02T08:00:00Z',
        'filename', 'new.xlsx', 'sheet', 'Sheet 1', 'range', 'A2:F3', 'label', ''
    )),
    jsonb_build_object('endpoint', 'monthly_labour_market_updates', 'rows', jsonb_build_array(
        jsonb_build_object('year', 2025, 'month', 1, 'total_employed', 30)
    ), 'source', jsonb_build_object(
        'endpoint', 'monthly_labour_market_updates', 'period', '2025-01-01T08:00:00Z',
        'date', '2026-01-02T08:00:00Z', 'filename', 'monthly.xlsx', 'sheet', 'Sheet3',
        'range', NULL, 'label', 'Monthly'
    ))
)) AS value;
GRANT SELECT ON payload TO ssot_lmmu;

SET LOCAL ROLE ssot_lmmu;
DO $$
DECLARE
    upload jsonb := (SELECT value FROM payload);
    result jsonb;
BEGIN
    IF (public.assess_ssot_upload(upload)->>'matches')::boolean THEN
        RAISE EXCEPTION 'Initial data unexpectedly matches.';
    END IF;
    result := public.apply_ssot_upload(upload);
    IF result <> '{"applied":true}' OR NOT (public.assess_ssot_upload(upload)->>'matches')::boolean THEN
        RAISE EXCEPTION 'Atomic write or read assessment failed.';
    END IF;
    IF (SELECT total_employed FROM monthly_labour_market_updates WHERE year=2025 AND month=2) <> 20 THEN
        RAISE EXCEPTION 'Another monthly period was overwritten.';
    END IF;
    IF (SELECT author FROM sources WHERE endpoint='skills') IS DISTINCT FROM 'Original author' THEN
        RAISE EXCEPTION 'An omitted author overwrote existing provenance.';
    END IF;
    PERFORM public.apply_ssot_upload(upload);
    IF (SELECT count(*) FROM skills) <> 2 THEN
        RAISE EXCEPTION 'Repeated replacement duplicated rows.';
    END IF;
    DELETE FROM skills WHERE ctid = (SELECT ctid FROM skills LIMIT 1);
    IF (public.assess_ssot_upload(upload)->>'matches')::boolean THEN
        RAISE EXCEPTION 'Assessment missed a duplicate-count difference.';
    END IF;
    PERFORM public.apply_ssot_upload(upload);
    UPDATE sources SET filename='unexpected.xlsx' WHERE endpoint='skills';
    IF (public.assess_ssot_upload(upload)->>'matches')::boolean THEN
        RAISE EXCEPTION 'Assessment missed changed provenance.';
    END IF;
END;
$$;
RESET ROLE;

-- A source error after both row changes must roll back every affected table.
CREATE FUNCTION public.reject_upload_source() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'Injected source failure';
END;
$$;
CREATE TRIGGER reject_upload_source BEFORE UPDATE ON public.sources
    FOR EACH ROW WHEN (OLD.endpoint = 'monthly_labour_market_updates')
    EXECUTE FUNCTION public.reject_upload_source();
CREATE TEMP TABLE before_skills AS TABLE public.skills;
CREATE TEMP TABLE before_monthly AS TABLE public.monthly_labour_market_updates;
CREATE TEMP TABLE before_sources AS TABLE public.sources;
UPDATE payload SET value = jsonb_set(
    jsonb_set(value, '{datasets,0,rows,0,importance}', '99'),
    '{datasets,1,rows,0,total_employed}', '99'
);
DO $$
BEGIN
    BEGIN
        PERFORM public.apply_ssot_upload((SELECT value FROM payload));
        RAISE EXCEPTION 'Source failure not raised';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM <> 'Injected source failure' THEN RAISE; END IF;
    END;
    IF EXISTS ((TABLE public.skills EXCEPT ALL TABLE before_skills) UNION ALL
               (TABLE before_skills EXCEPT ALL TABLE public.skills)) OR
       EXISTS ((TABLE public.monthly_labour_market_updates EXCEPT ALL TABLE before_monthly) UNION ALL
               (TABLE before_monthly EXCEPT ALL TABLE public.monthly_labour_market_updates)) OR
       EXISTS ((TABLE public.sources EXCEPT ALL TABLE before_sources) UNION ALL
               (TABLE before_sources EXCEPT ALL TABLE public.sources)) THEN
        RAISE EXCEPTION 'A failed transaction changed data.';
    END IF;
END;
$$;
DROP TRIGGER reject_upload_source ON public.sources;

-- Permission errors must not be bypassed by the RPC.
REVOKE INSERT ON public.skills FROM ssot_lmmu;
SET LOCAL ROLE ssot_lmmu;
DO $$
BEGIN
    BEGIN
        PERFORM public.apply_ssot_upload((SELECT value FROM payload));
        RAISE EXCEPTION 'Missing INSERT permission was ignored';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    IF (SELECT count(*) FROM skills) <> 2 THEN
        RAISE EXCEPTION 'Failed insert did not roll back deletion.';
    END IF;
END;
$$;
RESET ROLE;
GRANT INSERT ON public.skills TO ssot_lmmu;
REVOKE SELECT ON public.skills FROM ssot_lmmu;
SET LOCAL ROLE ssot_lmmu;
DO $$
BEGIN
    BEGIN
        PERFORM public.apply_ssot_upload((SELECT value FROM payload));
        RAISE EXCEPTION 'Missing SELECT permission was ignored';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
END;
$$;
RESET ROLE;
GRANT SELECT ON public.skills TO ssot_lmmu;
REVOKE UPDATE ON public.sources FROM ssot_lmmu;
SET LOCAL ROLE ssot_lmmu;
DO $$
BEGIN
    BEGIN
        PERFORM public.apply_ssot_upload((SELECT value FROM payload));
        RAISE EXCEPTION 'Missing source UPDATE permission was ignored';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
END;
$$;
RESET ROLE;
GRANT UPDATE ON public.sources TO ssot_lmmu;
SET LOCAL ROLE ssot_readonly;
DO $$
BEGIN
    BEGIN
        PERFORM public.apply_ssot_upload('{}');
        RAISE EXCEPTION 'Readonly role could invoke the write RPC';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
END;
$$;
RESET ROLE;

-- A cancellation raised after dataset deletion must also roll back.
CREATE FUNCTION public.cancel_upload() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'Injected cancellation' USING ERRCODE = '57014';
END;
$$;
CREATE TRIGGER cancel_upload BEFORE INSERT ON public.skills FOR EACH ROW EXECUTE FUNCTION public.cancel_upload();
DO $$
BEGIN
    BEGIN
        PERFORM public.apply_ssot_upload((SELECT value FROM payload));
        RAISE EXCEPTION 'Cancellation was ignored';
    EXCEPTION WHEN query_canceled THEN NULL;
    END;
    IF EXISTS ((TABLE public.skills EXCEPT ALL TABLE before_skills) UNION ALL
               (TABLE before_skills EXCEPT ALL TABLE public.skills)) OR
       EXISTS ((TABLE public.sources EXCEPT ALL TABLE before_sources) UNION ALL
               (TABLE before_sources EXCEPT ALL TABLE public.sources)) THEN
        RAISE EXCEPTION 'Cancelled transaction changed data.';
    END IF;
END;
$$;
DROP TRIGGER cancel_upload ON public.skills;

DO $$
DECLARE
    bad jsonb;
BEGIN
    FOREACH bad IN ARRAY ARRAY[
        '{}'::jsonb,
        '{"datasets":[]}'::jsonb,
        '{"datasets":[{"endpoint":"sources","rows":[{}],"source":{}}]}'::jsonb,
        jsonb_set((SELECT value FROM payload), '{datasets,0,rows,0,unknown_column}', '42'),
        jsonb_set((SELECT value FROM payload), '{datasets,0,rows,0,importance}', '"not numeric"'),
        jsonb_set((SELECT value FROM payload), '{datasets,0,rows}', '[]'),
        jsonb_set((SELECT value FROM payload), '{datasets,0,rows}', '[{}]'),
        jsonb_set((SELECT value FROM payload), '{datasets,1,rows,0,month}', '2')
    ] LOOP
        BEGIN
            PERFORM public.apply_ssot_upload(bad);
            RAISE EXCEPTION 'Invalid upload was accepted';
        EXCEPTION WHEN invalid_parameter_value OR invalid_text_representation THEN NULL;
        END;
    END LOOP;
END;
$$;

-- Exercise the skills-sized payload and verify all rows without API pagination.
UPDATE payload SET value = jsonb_set(value, '{datasets,0,rows}', (
    SELECT jsonb_agg(jsonb_build_object('noc', lpad(n::text, 5, '0'), 'importance', n % 6,
        'skills_competencies', NULL, 'importance_description', NULL, 'proficiency', NULL,
        'proficiency_description', NULL))
    FROM generate_series(1, 17640) n
));
SET LOCAL ROLE ssot_lmmu;
DO $$
BEGIN
    PERFORM public.apply_ssot_upload((SELECT value FROM payload));
    IF (SELECT count(*) FROM skills) <> 17640 OR
       NOT (public.assess_ssot_upload((SELECT value FROM payload))->>'matches')::boolean THEN
        RAISE EXCEPTION 'Large upload assessment failed.';
    END IF;
END;
$$;
RESET ROLE;
ROLLBACK;
\echo 'Upload RPC tests passed; all fixture changes rolled back.'
