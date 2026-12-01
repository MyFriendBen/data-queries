{{
  config(
    materialized='table',
    post_hook="{{ setup_white_label_rls(this.name) }}"
  )
}}

-- One row per screen x benefit (mirrors mart_current_benefits grain).
-- The pre-aggregated form (COUNT + GROUP BY tuple) caused a semi-join leak in
-- dashboard queries: tuple matches could pull in benefit counts from screens
-- outside the selected date range.  Exposing screen_id lets the dashboard SQL
-- filter with `WHERE screen_id IN (SELECT id FROM mart_screener_data WHERE ...)`
-- instead, which correctly enforces the date boundary.

-- Saved results keep the program name from when they were calculated. Map old names
-- of renamed programs to the current name (program_name_renames seed), so screens
-- from before and after a rename count as one benefit.
WITH renames AS (
    SELECT
        wl.white_label_id,
        r.old_name_abbreviated,
        r.new_name_abbreviated
    FROM {{ ref('program_name_renames') }} AS r
    INNER JOIN {{ ref('stg_white_label') }} AS wl
        ON r.white_label_code = wl.white_label_code
),

program_eligibility AS (
    SELECT
        pe.eligibility_snapshot_id,
        pe.white_label_id,
        pe.annual_value,
        COALESCE(rn.new_name_abbreviated, pe.name_abbreviated) AS name_abbreviated
    FROM {{ ref('stg_program_eligibility') }} AS pe
    LEFT JOIN renames AS rn
        ON
            pe.white_label_id = rn.white_label_id
            AND pe.name_abbreviated = rn.old_name_abbreviated
)

SELECT
    msd.id                                              AS screen_id,
    COALESCE(pn.text, pe.name_abbreviated)              AS benefit_display_name,
    pe.name_abbreviated                                 AS benefit_name,
    pe.annual_value,
    msd.white_label_id,
    msd.partner,
    msd.county,
    msd.submission_date,
    msd.utm_campaign,
    msd.utm_medium,
    msd.utm_source
FROM {{ ref('mart_screener_data') }} AS msd
INNER JOIN program_eligibility AS pe
    ON
        msd.latest_snapshot_id = pe.eligibility_snapshot_id
        AND pe.annual_value > 0
        AND msd.white_label_id = pe.white_label_id
-- The screen's own program row or the federal one it sees (federal winning a shared name).
LEFT JOIN {{ ref('stg_white_label_programs') }} AS wp
    ON
        pe.name_abbreviated = wp.name_abbreviated
        AND msd.white_label_id = wp.white_label_id
LEFT JOIN {{ source('django_apps', 'translations_translation_translation') }} AS pn
    ON
        wp.name_id = pn.master_id
        AND pn.language_code = 'en-us'
