SET statement_timeout = '30s';

CREATE TABLE IF NOT EXISTS public.otus_replication_test (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    payload text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

TRUNCATE TABLE public.otus_replication_test RESTART IDENTITY;

INSERT INTO public.otus_replication_test (payload)
SELECT md5(i::text)
FROM generate_series(1,10000) AS i;

SELECT count(*) AS total_rows
FROM public.otus_replication_test;

SELECT md5(string_agg(payload, ',' ORDER BY id)) AS checksum
FROM public.otus_replication_test;
