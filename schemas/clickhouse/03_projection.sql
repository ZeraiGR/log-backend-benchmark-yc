-- Optional Projection variant for Q1 (request_id lookup). Adds a
-- secondary copy of the data ordered by (request_id, timestamp).
-- Keep disabled by default; the analysis pipeline measures the size
-- delta against the base table to estimate projection overhead.
ALTER TABLE bench.hot_logs_base
    ADD PROJECTION IF NOT EXISTS proj_request_id (
        SELECT *
        ORDER BY request_id, timestamp
    );

ALTER TABLE bench.hot_logs_base MATERIALIZE PROJECTION proj_request_id;
