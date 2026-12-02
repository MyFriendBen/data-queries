# Metabase provider - only configure if Metabase is already set up
provider "metabase" {
  endpoint = "${var.metabase_url}/api"
  username = var.metabase_admin_email
  password = var.metabase_admin_password
}

resource "metabase_database" "bigquery" {
  count = var.bigquery_enabled ? 1 : 0

  name = "MFB BigQuery Analytics"
  bigquery_details = {
    service_account_key  = local.bigquery_key
    project_id           = var.gcp_project_id
    dataset_filters_type = "all"
    dataset_id           = var.bigquery_analytics_dataset
  }
}

resource "metabase_database" "postgres" {
  name = "MFB PostgreSQL Analytics"

  custom_details = {
    engine = "postgres"

    details_json = jsonencode({
      host             = var.database_host
      port             = var.database_port
      dbname           = var.database_name
      user             = var.global_db_credentials.username
      password         = var.global_db_credentials.password
      ssl              = var.database_ssl
      tunnel-enabled   = false
      advanced-options = false
    })

    redacted_attributes = [
      "password",
    ]
  }
}

# Tenant-specific PostgreSQL data sources (RLS filtered access)
# Each connection sets app.white_label_id via JDBC options so the STABLE
# mfb_current_white_label_id() function returns the tenant's ID, enabling
# Postgres to use the white_label_id index instead of seq-scanning.
resource "metabase_database" "tenant_postgres" {
  for_each = var.tenants

  name = "MFB PostgreSQL ${each.value.display_name}"

  custom_details = {
    engine = "postgres"

    details_json = jsonencode({
      host               = var.database_host
      port               = var.database_port
      dbname             = var.database_name
      user               = local.tenant_credentials[each.key].username
      password           = local.tenant_credentials[each.key].password
      ssl                = var.database_ssl
      tunnel-enabled     = false
      advanced-options   = true
      additional-options = "options=-c%20app.white_label_id=${each.value.white_label_id}"
    })

    redacted_attributes = [
      "password",
    ]
  }

  # Blocks before the connection is created, rather than provisioning one that
  # bypasses row-level security. The global credential is the dbt build user, which
  # owns the analytics tables; the RLS policy is TO PUBLIC and the tables are not
  # FORCE ROW LEVEL SECURITY, so the owner is exempt, the app.white_label_id GUC is
  # ignored, and the connection serves every tenant's rows to that tenant's Viewers
  # and Editors. Also rejects an empty or misnamed username, and cross-checks the
  # embedded ID against white_label_id — the role name and the GUC are set from
  # separate inputs and nothing else compares them.
  lifecycle {
    precondition {
      condition = can(regex(
        "^wl_[a-z_]+_${each.value.white_label_id}_ro$",
        nonsensitive(local.tenant_credentials[each.key].username)
      ))
      error_message = join(" ", [
        "Tenant '${each.key}' must connect as its own read-only role named",
        "wl_<state>_${each.value.white_label_id}_ro (white_label_id ${each.value.white_label_id}).",
        "An unset <STATE>_DB_USER/<STATE>_DB_PASS falls back to the global, RLS-exempt owner",
        "credential and would expose every tenant's rows; a role whose embedded ID disagrees",
        "with white_label_id points the dashboard at the wrong white label.",
        "Create the role and set the secrets in the production environment, then re-run.",
        "See README 'Wire Up CI Credentials'.",
      ])
    }
  }
}

# Wait for Metabase to sync database schemas before creating cards/dashboards
#
# NOTE: This only sleeps on initial creation. When enabling a NEW data source
# (e.g. BigQuery for the first time), the sleep already exists in state and
# won't re-trigger, so Metabase won't have time to discover the new tables.
# The first apply will fail on the table lookup; just re-run the workflow and
# the second apply will succeed once Metabase has finished syncing.
resource "time_sleep" "wait_for_database_sync" {
  depends_on = [
    metabase_database.bigquery,
    metabase_database.postgres,
    metabase_database.tenant_postgres,
  ]

  create_duration = "${var.database_sync_wait_seconds}s"
}

# Get the table reference from PostgreSQL
data "metabase_table" "screen_summary_table" {
  depends_on = [time_sleep.wait_for_database_sync]

  name   = "mart_screener_data"
  schema = "analytics"
  db_id  = tonumber(metabase_database.postgres.id)
}

# Get tenant-specific table references from PostgreSQL
data "metabase_table" "tenant_screen_summary_tables" {
  for_each = var.tenants

  depends_on = [time_sleep.wait_for_database_sync]

  name   = "mart_screener_data"
  schema = "analytics"
  db_id  = tonumber(metabase_database.tenant_postgres[each.key].id)
}

# Look up Metabase field IDs for filter columns (needed for field filter multi-select).
# Field IDs are environment-specific; this script queries the Metabase API at plan time.
data "external" "filter_field_ids" {
  depends_on = [time_sleep.wait_for_database_sync]

  program = ["python3", "${path.module}/scripts/get_field_ids.py"]

  query = {
    metabase_url = var.metabase_url
    username     = var.metabase_admin_email
    password     = var.metabase_admin_password
    database_ids = jsonencode({
      for k, v in var.tenants : k => metabase_database.tenant_postgres[k].id
    })
    field_names = jsonencode(["partner", "county", "utm_campaign", "utm_medium", "utm_source"])
  }
}

# Global collection for admin-level analytics
resource "metabase_collection" "global" {
  depends_on = [time_sleep.wait_for_database_sync]

  name = "Global"
}

# Tenant collections - created sequentially to avoid Metabase race condition
# When adding new tenants, add a new resource and chain it to the previous one
#
# NOTE: Ideally we'd use for_each here, but Metabase has a race condition when
# creating multiple collections concurrently (duplicate key error in
# collection_permission_graph_revision). Tested with provider v0.14.0 and
# the issue persists. If fixed in a future version, replace with:
#
#   resource "metabase_collection" "tenant_collection" {
#     for_each   = var.tenants
#     name       = each.value.display_name
#     depends_on = [metabase_collection.global]
#   }
#   locals { tenant_collection_map = metabase_collection.tenant_collection }

resource "metabase_collection" "tenant_collection_nc" {
  name       = "North Carolina"
  depends_on = [metabase_collection.global]
}

resource "metabase_collection" "tenant_collection_co" {
  name       = "Colorado"
  depends_on = [metabase_collection.tenant_collection_nc]
}

resource "metabase_collection" "tenant_collection_tx" {
  name       = "Texas"
  depends_on = [metabase_collection.tenant_collection_co]
}

resource "metabase_collection" "tenant_collection_wa" {
  name       = "Washington"
  depends_on = [metabase_collection.tenant_collection_tx]
}

resource "metabase_collection" "tenant_collection_il" {
  name       = "Illinois"
  depends_on = [metabase_collection.tenant_collection_wa]
}

resource "metabase_collection" "tenant_collection_ma" {
  name       = "Massachusetts"
  depends_on = [metabase_collection.tenant_collection_il]
}

resource "metabase_collection" "tenant_collection_cesn" {
  name       = "CESN"
  depends_on = [metabase_collection.tenant_collection_ma]
}

resource "metabase_collection" "tenant_collection_co_tax_calculator" {
  name       = "CO Tax Calculator"
  depends_on = [metabase_collection.tenant_collection_cesn]
}

resource "metabase_collection" "tenant_collection_ks" {
  name       = "Kansas"
  depends_on = [metabase_collection.tenant_collection_co_tax_calculator]
}

resource "metabase_collection" "tenant_collection_mo" {
  name       = "Missouri"
  depends_on = [metabase_collection.tenant_collection_ks]
}

# Referrer overlay collection (not a tenant / white label). CU Denver is the
# `cudenver` referrer inside the CO white label; its dashboard is scoped by a
# hard-coded referrer predicate on top of the CO connection's white-label RLS.
# See cu_denver_dashboard.tf.
resource "metabase_collection" "cu_denver" {
  name       = "CU Denver"
  depends_on = [metabase_collection.tenant_collection_mo]
}

# Referrer overlay collection (not a tenant / white label). CPAL (Child
# Poverty Action Lab) is a partner inside the TX white label — same pattern
# as CU Denver inside CO. See cpal_dashboard.tf and MFB-1198.
resource "metabase_collection" "cpal" {
  name       = "CPAL"
  depends_on = [metabase_collection.cu_denver]
}

# Referrer overlay collection (not a tenant / white label). 211 Metro Chicago
# is the `211_metro_chicago` referrer inside the IL white label — same pattern as CPAL
# inside TX. Its dashboard is an entry in local.referrer_dashboards
# (referrer_dashboards.tf). See MFB-1884.
resource "metabase_collection" "chicago211" {
  name       = "211 Metro Chicago"
  depends_on = [metabase_collection.cpal]
}

# Referrer dashboard collections — one per entry in local.referrer_dashboards
# (referrer_dashboards.tf), chained like the ones above. Chain the next one off
# metabase_collection.nj211.
resource "metabase_collection" "dpp" {
  name       = "Denver Preschool Program"
  depends_on = [metabase_collection.chicago211]
}

# New Jersey tenant collection (MFB-2534). Chained at the end rather than after
# tenant_collection_mo so no existing collection's depends_on has to change.
resource "metabase_collection" "tenant_collection_nj" {
  name       = "New Jersey"
  depends_on = [metabase_collection.dpp]
}

# 2-1-1 New Jersey referrer dashboard collection: the `211nj` referrer inside the
# NJ white label. An entry in local.referrer_dashboards (referrer_dashboards.tf).
resource "metabase_collection" "nj211" {
  name       = "2-1-1 New Jersey"
  depends_on = [metabase_collection.tenant_collection_nj]
}

# Map for other resources to reference tenant collections by key
locals {
  tenant_collection_map = {
    nc                = metabase_collection.tenant_collection_nc
    co                = metabase_collection.tenant_collection_co
    tx                = metabase_collection.tenant_collection_tx
    wa                = metabase_collection.tenant_collection_wa
    il                = metabase_collection.tenant_collection_il
    ma                = metabase_collection.tenant_collection_ma
    cesn              = metabase_collection.tenant_collection_cesn
    ks                = metabase_collection.tenant_collection_ks
    mo                = metabase_collection.tenant_collection_mo
    nj                = metabase_collection.tenant_collection_nj
    co_tax_calculator = metabase_collection.tenant_collection_co_tax_calculator
  }

  # Scorecard counts for Overall Performance top row:
  # with tax credits: Completed Screeners, Qualified for Benefits %, Median Annual Benefits,
  #                   Median Monthly Benefits, Qualified for Tax Credits %, Median Annual Tax Credits = 6
  # without tax credits: first 4 only
  alltime_scorecard_count = { for k, v in var.tenants : k => local.tenant_features[k].has_tax_credits ? 6 : 4 }
  alltime_scorecard_width = { for k, v in var.tenants : k => 24 / local.alltime_scorecard_count[k] }
}


# Screen count card using PostgreSQL data
resource "metabase_card" "screen_count" {
  json = jsonencode({
    name                = "Completed Screens"
    description         = "Total count of completed screens from PostgreSQL"
    collection_id       = tonumber(metabase_collection.global.id)
    collection_position = null
    cache_ttl           = null
    query_type          = "query"
    dataset_query = {
      database = data.metabase_table.screen_summary_table.db_id
      query = {
        source-table = data.metabase_table.screen_summary_table.id
        aggregation = [
          ["count"]
        ]
      }
      type = "query"
    }
    parameter_mappings     = []
    display                = "scalar"
    visualization_settings = {}
    parameters             = []
  })
}

# Tenant-specific screen count cards using shared template
resource "metabase_card" "tenant_screen_count" {
  for_each = var.tenants

  json = jsonencode(merge(local.screen_count_card_config, {
    # Override just the tenant-specific parts
    collection_id = tonumber(local.tenant_collection_map[each.key].id)
    dataset_query = merge(local.screen_count_card_config.dataset_query, {
      database = tonumber(data.metabase_table.tenant_screen_summary_tables[each.key].db_id)
      query = merge(local.screen_count_card_config.dataset_query.query, {
        source-table = tonumber(data.metabase_table.tenant_screen_summary_tables[each.key].id)
      })
    })
  }))
}

# Tenant-specific median annual benefits scorecard
resource "metabase_card" "tenant_median_annual_benefits" {
  for_each = var.tenants

  json = jsonencode(merge(local.tenant_scorecard_config, {
    name          = "Median Annual Benefits"
    collection_id = tonumber(local.tenant_collection_map[each.key].id)
    dataset_query = {
      type     = "native"
      database = tonumber(metabase_database.tenant_postgres[each.key].id)
      native = {
        query           = "SELECT PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY non_tax_credit_benefits_annual) AS median FROM analytics.mart_screener_data WHERE non_tax_credit_benefits_annual > 0 [[AND {{submission_date}}]] [[AND {{partner}}]] [[AND {{county}}]] [[AND {{utm_campaign}}]] [[AND {{utm_medium}}]] [[AND {{utm_source}}]]"
        "template-tags" = local.filter_template_tags[each.key]
      }
    }
    visualization_settings = {
      "scalar.field"    = "median"
      "column_settings" = { "[\"name\",\"median\"]" = local.currency_format_0 }
    }
  }))
}

# Tenant-specific median monthly benefits scorecard
resource "metabase_card" "tenant_median_monthly_benefits" {
  for_each = var.tenants

  json = jsonencode(merge(local.tenant_scorecard_config, {
    name          = "Median Monthly Benefits"
    collection_id = tonumber(local.tenant_collection_map[each.key].id)
    dataset_query = {
      type     = "native"
      database = tonumber(metabase_database.tenant_postgres[each.key].id)
      native = {
        query           = "SELECT PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY non_tax_credit_benefits_annual / 12.0) AS median FROM analytics.mart_screener_data WHERE non_tax_credit_benefits_annual > 0 [[AND {{submission_date}}]] [[AND {{partner}}]] [[AND {{county}}]] [[AND {{utm_campaign}}]] [[AND {{utm_medium}}]] [[AND {{utm_source}}]]"
        "template-tags" = local.filter_template_tags[each.key]
      }
    }
    visualization_settings = {
      "scalar.field"    = "median"
      "column_settings" = { "[\"name\",\"median\"]" = local.currency_format_0 }
    }
  }))
}

# Tenant-specific median annual tax credits scorecard
resource "metabase_card" "tenant_median_annual_tax_credits" {
  for_each = var.tenants

  json = jsonencode(merge(local.tenant_scorecard_config, {
    name          = "Median Annual Tax Credits"
    collection_id = tonumber(local.tenant_collection_map[each.key].id)
    dataset_query = {
      type     = "native"
      database = tonumber(metabase_database.tenant_postgres[each.key].id)
      native = {
        query           = "SELECT PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY tax_credits_annual) AS median FROM analytics.mart_screener_data WHERE tax_credits_annual > 0 [[AND {{submission_date}}]] [[AND {{partner}}]] [[AND {{county}}]] [[AND {{utm_campaign}}]] [[AND {{utm_medium}}]] [[AND {{utm_source}}]]"
        "template-tags" = local.filter_template_tags[each.key]
      }
    }
    visualization_settings = {
      "scalar.field"    = "median"
      "column_settings" = { "[\"name\",\"median\"]" = local.currency_format_0 }
    }
  }))
}

# Tenant-specific summary metric: Total Individuals (sum of household_size)
resource "metabase_card" "tenant_total_individuals" {
  for_each = var.tenants

  json = jsonencode(merge(local.tenant_scorecard_config, {
    name          = "Total Individuals"
    collection_id = tonumber(local.tenant_collection_map[each.key].id)
    dataset_query = {
      type     = "native"
      database = tonumber(metabase_database.tenant_postgres[each.key].id)
      native = {
        query           = "SELECT COALESCE(SUM(household_size), 0) AS total FROM analytics.mart_screener_data WHERE 1=1 [[AND {{submission_date}}]] [[AND {{partner}}]] [[AND {{county}}]] [[AND {{utm_campaign}}]] [[AND {{utm_medium}}]] [[AND {{utm_source}}]]"
        "template-tags" = local.filter_template_tags[each.key]
      }
    }
    visualization_settings = { "scalar.field" = "total" }
  }))
}

# Tenant-specific summary metric: Total Benefits (non-tax + tax annual)
resource "metabase_card" "tenant_total_benefits" {
  for_each = var.tenants

  json = jsonencode(merge(local.tenant_scorecard_config, {
    name          = "Total Benefits"
    collection_id = tonumber(local.tenant_collection_map[each.key].id)
    dataset_query = {
      type     = "native"
      database = tonumber(metabase_database.tenant_postgres[each.key].id)
      native = {
        query           = "SELECT COALESCE(SUM(non_tax_credit_benefits_annual), 0) + COALESCE(SUM(tax_credits_annual), 0) AS total FROM analytics.mart_screener_data WHERE 1=1 [[AND {{submission_date}}]] [[AND {{partner}}]] [[AND {{county}}]] [[AND {{utm_campaign}}]] [[AND {{utm_medium}}]] [[AND {{utm_source}}]]"
        "template-tags" = local.filter_template_tags[each.key]
      }
    }
    visualization_settings = {
      "scalar.field"    = "total"
      "column_settings" = { "[\"name\",\"total\"]" = local.currency_format_0 }
    }
  }))
}

# Tenant-specific summary metric: Non-Tax Benefits (sum of non_tax_credit_benefits_annual)
resource "metabase_card" "tenant_total_non_tax_benefits" {
  for_each = var.tenants

  json = jsonencode(merge(local.tenant_scorecard_config, {
    name          = "Non-Tax Benefits"
    collection_id = tonumber(local.tenant_collection_map[each.key].id)
    dataset_query = {
      type     = "native"
      database = tonumber(metabase_database.tenant_postgres[each.key].id)
      native = {
        query           = "SELECT COALESCE(SUM(non_tax_credit_benefits_annual), 0) AS total FROM analytics.mart_screener_data WHERE 1=1 [[AND {{submission_date}}]] [[AND {{partner}}]] [[AND {{county}}]] [[AND {{utm_campaign}}]] [[AND {{utm_medium}}]] [[AND {{utm_source}}]]"
        "template-tags" = local.filter_template_tags[each.key]
      }
    }
    visualization_settings = {
      "scalar.field"    = "total"
      "column_settings" = { "[\"name\",\"total\"]" = local.currency_format_0 }
    }
  }))
}

# Tenant-specific summary metric: Tax Benefits (sum of tax_credits_annual)
resource "metabase_card" "tenant_total_tax_benefits" {
  for_each = var.tenants

  json = jsonencode(merge(local.tenant_scorecard_config, {
    name          = "Tax Benefits"
    collection_id = tonumber(local.tenant_collection_map[each.key].id)
    dataset_query = {
      type     = "native"
      database = tonumber(metabase_database.tenant_postgres[each.key].id)
      native = {
        query           = "SELECT COALESCE(SUM(tax_credits_annual), 0) AS total FROM analytics.mart_screener_data WHERE 1=1 [[AND {{submission_date}}]] [[AND {{partner}}]] [[AND {{county}}]] [[AND {{utm_campaign}}]] [[AND {{utm_medium}}]] [[AND {{utm_source}}]]"
        "template-tags" = local.filter_template_tags[each.key]
      }
    }
    visualization_settings = {
      "scalar.field"    = "total"
      "column_settings" = { "[\"name\",\"total\"]" = local.currency_format_0 }
    }
  }))
}

# Tenant-specific daily screeners bar chart (last 7 days)
resource "metabase_card" "tenant_daily_screeners_7d" {
  for_each = var.tenants

  json = jsonencode(merge(local.tenant_card_base_config, {
    name          = "Daily Screeners"
    collection_id = tonumber(local.tenant_collection_map[each.key].id)
    display       = "bar"
    dataset_query = {
      type     = "native"
      database = tonumber(metabase_database.tenant_postgres[each.key].id)
      native = {
        query           = "SELECT submission_date, count(*) AS screeners FROM analytics.mart_screener_data WHERE 1=1 [[AND {{submission_date}}]] [[AND {{partner}}]] [[AND {{county}}]] [[AND {{utm_campaign}}]] [[AND {{utm_medium}}]] [[AND {{utm_source}}]] GROUP BY submission_date ORDER BY submission_date"
        "template-tags" = local.filter_template_tags[each.key]
      }
    }
    visualization_settings = {
      "graph.dimensions"        = ["SUBMISSION_DATE"]
      "graph.metrics"           = ["SCREENERS"]
      "graph.x_axis.title_text" = "Date"
      "graph.y_axis.title_text" = "Screeners Completed"
      "graph.show_values"       = true
    }
  }))
}

# Tenant-specific top partners table
resource "metabase_card" "tenant_top_partners" {
  for_each = var.tenants

  json = jsonencode(merge(local.tenant_table_card_config, {
    name          = "Which Partners Did The Screeners Come From?"
    collection_id = tonumber(local.tenant_collection_map[each.key].id)
    dataset_query = {
      type     = "native"
      database = tonumber(metabase_database.tenant_postgres[each.key].id)
      native = {
        query           = templatefile("${path.module}/sql/top_partners.sql", {})
        "template-tags" = local.filter_template_tags[each.key]
      }
    }
    visualization_settings = merge(local.tenant_table_card_config.visualization_settings, {
      "table.row_index" = true
      "column_settings" = {
        "[\"name\",\"# of Screeners\"]" = local.show_minibar_true
        "[\"name\",\"% of Screeners\"]" = merge(
          local.show_minibar_true,
          local.number_format_percent_0
        )
      }
    })
  }))
}

# Tenant-specific top counties table
resource "metabase_card" "tenant_top_counties" {
  for_each = var.tenants

  json = jsonencode(merge(local.tenant_table_card_config, {
    name          = "Which Counties Did The Screeners Come From?"
    collection_id = tonumber(local.tenant_collection_map[each.key].id)
    dataset_query = {
      type     = "native"
      database = tonumber(metabase_database.tenant_postgres[each.key].id)
      native = {
        query           = templatefile("${path.module}/sql/top_counties.sql", {})
        "template-tags" = local.filter_template_tags[each.key]
      }
    }
    visualization_settings = merge(local.tenant_table_card_config.visualization_settings, {
      "table.row_index" = true
      "column_settings" = {
        "[\"name\",\"# of Screeners\"]" = local.show_minibar_true
        "[\"name\",\"% of Screeners\"]" = merge(
          local.show_minibar_true,
          local.number_format_percent_0
        )
      }
    })
  }))
}

# Helper card for partner filter dropdown values.
# The inner subquery (WHERE is_partner = false) excludes generic options (Friend, Google, etc.)
# from the partner filter. Although it looks unscoped, each Metabase instance connects to a
# tenant-specific DB with RLS applied, so mart_referrer_codes only contains that WL's rows at
# query time. No cross-WL contamination is possible.
resource "metabase_card" "tenant_partner_values" {
  for_each = var.tenants

  json = jsonencode(merge(local.tenant_card_base_config, {
    name          = "Partner Values (Filter Helper)"
    collection_id = tonumber(local.tenant_collection_map[each.key].id)
    display       = "table"
    dataset_query = {
      type     = "native"
      database = tonumber(metabase_database.tenant_postgres[each.key].id)
      native   = { query = "SELECT DISTINCT partner FROM analytics.mart_screener_data WHERE partner IS NOT NULL AND partner NOT IN (SELECT partner FROM analytics.mart_referrer_codes WHERE is_partner = false AND partner IS NOT NULL) UNION SELECT DISTINCT partner FROM analytics.mart_referrer_codes WHERE is_partner = true AND partner IS NOT NULL ORDER BY partner" }
    }
  }))
}

# Helper card for county filter dropdown values
resource "metabase_card" "tenant_county_values" {
  for_each = var.tenants

  json = jsonencode(merge(local.tenant_card_base_config, {
    name          = "County Values (Filter Helper)"
    collection_id = tonumber(local.tenant_collection_map[each.key].id)
    display       = "table"
    dataset_query = {
      type     = "native"
      database = tonumber(metabase_database.tenant_postgres[each.key].id)
      native   = { query = "SELECT DISTINCT county FROM analytics.mart_screener_data WHERE county IS NOT NULL AND county <> '' ORDER BY county" }
    }
  }))
}

# Helper cards for UTM filter dropdown values (tenants with has_utm_filters)
resource "metabase_card" "tenant_utm_campaign_values" {
  for_each = { for k, v in var.tenants : k => v if local.tenant_features[k].has_utm_filters }

  json = jsonencode(merge(local.tenant_card_base_config, {
    name          = "UTM Campaign Values (Filter Helper)"
    collection_id = tonumber(local.tenant_collection_map[each.key].id)
    display       = "table"
    dataset_query = {
      type     = "native"
      database = tonumber(metabase_database.tenant_postgres[each.key].id)
      native   = { query = "SELECT DISTINCT utm_campaign FROM analytics.mart_screener_data WHERE utm_campaign IS NOT NULL AND utm_campaign <> '' ORDER BY utm_campaign" }
    }
  }))
}

resource "metabase_card" "tenant_utm_medium_values" {
  for_each = { for k, v in var.tenants : k => v if local.tenant_features[k].has_utm_filters }

  json = jsonencode(merge(local.tenant_card_base_config, {
    name          = "UTM Medium Values (Filter Helper)"
    collection_id = tonumber(local.tenant_collection_map[each.key].id)
    display       = "table"
    dataset_query = {
      type     = "native"
      database = tonumber(metabase_database.tenant_postgres[each.key].id)
      native   = { query = "SELECT DISTINCT utm_medium FROM analytics.mart_screener_data WHERE utm_medium IS NOT NULL AND utm_medium <> '' ORDER BY utm_medium" }
    }
  }))
}

resource "metabase_card" "tenant_utm_source_values" {
  for_each = { for k, v in var.tenants : k => v if local.tenant_features[k].has_utm_filters }

  json = jsonencode(merge(local.tenant_card_base_config, {
    name          = "UTM Source Values (Filter Helper)"
    collection_id = tonumber(local.tenant_collection_map[each.key].id)
    display       = "table"
    dataset_query = {
      type     = "native"
      database = tonumber(metabase_database.tenant_postgres[each.key].id)
      native   = { query = "SELECT DISTINCT utm_source FROM analytics.mart_screener_data WHERE utm_source IS NOT NULL AND utm_source <> '' ORDER BY utm_source" }
    }
  }))
}

# Dashboard that shows analytics data (global aggregate across all tenants)
resource "metabase_dashboard" "analytics" {
  name                = "MFB Analytics Dashboard"
  description         = "Aggregate analytics across all white labels"
  collection_id       = tonumber(metabase_collection.global.id)
  collection_position = 1

  tabs_json = jsonencode([
    { id = 1, name = "•      Summary" },
    { id = 2, name = "•      Households" },
    { id = 3, name = "•      Benefits & Needs" },
    # All-states screener analytics tabs (global versions of the per-tenant
    # screener tabs). Cards are the global_screener_* resources.
    { id = 4, name = "•      Engagement Overview" },
    { id = 5, name = "•      Engagement by Step" },
    { id = 6, name = "•      Results Page" },
    { id = 7, name = "•      Share & Save" },
  ])

  # Same ordering requirement as tenant_analytics: the provider fails an apply
  # with "inconsistent result" unless cards_json is in the order Metabase returns
  # it (dashboard_tab_id, then row, then col). Assemble the cards unsorted in the
  # local below and sort them here, rather than hand-ordering every layout block.
  # See tenant_analytics for the full rationale; the key encoding is identical.
  cards_json = jsonencode([
    for entry in sort([
      for i, c in local.analytics_cards :
      format("%05d|%05d|%05d|%05d", c.dashboard_tab_id, c.row, c.col, i)
    ]) :
    local.analytics_cards[tonumber(element(split("|", entry), length(split("|", entry)) - 1))]
  ])
}

locals {
  # Global analytics dashboard cards, assembled unsorted; the resource above
  # sorts them into the (tab, row, col) order Metabase returns.
  analytics_cards = concat(
    # -------------------------------------------------------------------------
    # Tab 1: Overall Performance
    # -------------------------------------------------------------------------
    [
      # Row 0: 6 scorecards (4 cols each = 24 total)
      {
        card_id                = tonumber(metabase_card.global_completed_screeners.id)
        dashboard_tab_id       = 1
        row                    = 0
        col                    = 0
        size_x                 = 4
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_qualified_for_benefits_pct.id)
        dashboard_tab_id       = 1
        row                    = 0
        col                    = 4
        size_x                 = 4
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_median_annual_benefits.id)
        dashboard_tab_id       = 1
        row                    = 0
        col                    = 8
        size_x                 = 4
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_median_monthly_benefits.id)
        dashboard_tab_id       = 1
        row                    = 0
        col                    = 12
        size_x                 = 4
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_qualified_for_tax_creds_pct.id)
        dashboard_tab_id       = 1
        row                    = 0
        col                    = 16
        size_x                 = 4
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_median_annual_tax_credits.id)
        dashboard_tab_id       = 1
        row                    = 0
        col                    = 20
        size_x                 = 4
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      # Row 4: Daily screeners bar chart (full width)
      {
        card_id                = tonumber(metabase_card.global_daily_screeners_7d.id)
        dashboard_tab_id       = 1
        row                    = 4
        col                    = 0
        size_x                 = 24
        size_y                 = 6
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      # Row 10: Top partners + top counties side-by-side
      {
        card_id                = tonumber(metabase_card.global_top_partners.id)
        dashboard_tab_id       = 1
        row                    = 10
        col                    = 0
        size_x                 = 12
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_top_counties.id)
        dashboard_tab_id       = 1
        row                    = 10
        col                    = 12
        size_x                 = 12
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
    ],
    # -------------------------------------------------------------------------
    # Tab 2: Households
    # -------------------------------------------------------------------------
    [
      # Row 0: 6 scorecards
      {
        card_id                = tonumber(metabase_card.global_completed_screeners.id)
        dashboard_tab_id       = 2
        row                    = 0
        col                    = 0
        size_x                 = 4
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_median_household_size.id)
        dashboard_tab_id       = 2
        row                    = 0
        col                    = 4
        size_x                 = 4
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_median_household_assets.id)
        dashboard_tab_id       = 2
        row                    = 0
        col                    = 8
        size_x                 = 4
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_median_annual_income.id)
        dashboard_tab_id       = 2
        row                    = 0
        col                    = 12
        size_x                 = 4
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_median_monthly_income.id)
        dashboard_tab_id       = 2
        row                    = 0
        col                    = 16
        size_x                 = 4
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_median_monthly_expenses.id)
        dashboard_tab_id       = 2
        row                    = 0
        col                    = 20
        size_x                 = 4
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      # Row 4: Text block + age distribution charts
      {
        card_id            = null
        dashboard_tab_id   = 2
        row                = 4
        col                = 0
        size_x             = 6
        size_y             = 8
        parameter_mappings = []
        series             = []
        visualization_settings = {
          virtual_card = {
            name                   = null
            dataset_query          = {}
            display                = "text"
            visualization_settings = {}
          }
          text = "### Heads of Household\nThe head of household is the person who filled out the screener. If there is more than one adult in the household, the head of household is the oldest adult.\n\n### Age Groups\nAge bins follow U.S. Census Bureau conventions.\n\n**Head of Household:** 0-18, 19-24, 25-44, 45-64, 65+\n**All Members:** <5, 5-18, 19-24, 25-44, 45-64, 65+"
        }
      },
      {
        card_id                = tonumber(metabase_card.global_head_of_household_ages.id)
        dashboard_tab_id       = 2
        row                    = 4
        col                    = 6
        size_x                 = 9
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_household_member_ages.id)
        dashboard_tab_id       = 2
        row                    = 4
        col                    = 15
        size_x                 = 9
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      # Row 12: Household sizes + languages
      {
        card_id                = tonumber(metabase_card.global_household_sizes.id)
        dashboard_tab_id       = 2
        row                    = 12
        col                    = 0
        size_x                 = 12
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_household_languages.id)
        dashboard_tab_id       = 2
        row                    = 12
        col                    = 12
        size_x                 = 12
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      # Row 20: Text block + income/assets distributions
      {
        card_id            = null
        dashboard_tab_id   = 2
        row                = 20
        col                = 0
        size_x             = 6
        size_y             = 8
        parameter_mappings = []
        series             = []
        visualization_settings = {
          virtual_card = {
            name                   = null
            dataset_query          = {}
            display                = "text"
            visualization_settings = {}
          }
          text = "### Household Assets & Income\nAssets include savings, checking, and investment accounts.\n\nHouseholds reporting **$50,000+** in assets are likely homeowners (home equity included)."
        }
      },
      {
        card_id                = tonumber(metabase_card.global_household_income_distribution.id)
        dashboard_tab_id       = 2
        row                    = 20
        col                    = 6
        size_x                 = 9
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_household_assets_distribution.id)
        dashboard_tab_id       = 2
        row                    = 20
        col                    = 15
        size_x                 = 9
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      # Row 28: Income streams + expenses tables
      {
        card_id                = tonumber(metabase_card.global_income_streams.id)
        dashboard_tab_id       = 2
        row                    = 28
        col                    = 0
        size_x                 = 12
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_common_expenses.id)
        dashboard_tab_id       = 2
        row                    = 28
        col                    = 12
        size_x                 = 12
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
    ],
    # -------------------------------------------------------------------------
    # Tab 3: Benefits & Immediate Needs
    # -------------------------------------------------------------------------
    [
      {
        card_id            = null
        dashboard_tab_id   = 3
        row                = 0
        col                = 0
        size_x             = 24
        size_y             = 2
        parameter_mappings = []
        series             = []
        visualization_settings = {
          virtual_card = {
            name                   = null
            dataset_query          = {}
            display                = "text"
            visualization_settings = {}
          }
          text = "# Live | Benefits & Immediate Needs"
        }
      },
      {
        card_id                = tonumber(metabase_card.global_completed_screeners.id)
        dashboard_tab_id       = 3
        row                    = 2
        col                    = 0
        size_x                 = 6
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_already_had_benefits_pct.id)
        dashboard_tab_id       = 3
        row                    = 2
        col                    = 6
        size_x                 = 6
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_qualified_for_benefits_pct.id)
        dashboard_tab_id       = 3
        row                    = 2
        col                    = 12
        size_x                 = 6
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_qualified_for_tax_creds_pct.id)
        dashboard_tab_id       = 3
        row                    = 2
        col                    = 18
        size_x                 = 6
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_current_benefits_table.id)
        dashboard_tab_id       = 3
        row                    = 6
        col                    = 0
        size_x                 = 12
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_qualified_benefits_table.id)
        dashboard_tab_id       = 3
        row                    = 6
        col                    = 12
        size_x                 = 12
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_immediate_needs_table.id)
        dashboard_tab_id       = 3
        row                    = 14
        col                    = 0
        size_x                 = 12
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
    ],
    # -------------------------------------------------------------------------
    # Tab 4: Engagement Overview (all-states screener)
    # Mirrors tenant_dashboard_screener_overview_layout grid positions.
    # Epoch note (row 0) via its own list so the text-card object type doesn't
    # clash with the data-card tuple in the ? : ternary.
    # -------------------------------------------------------------------------
    var.bigquery_enabled ? [{
      card_id                = null
      dashboard_tab_id       = 4
      row                    = 0
      col                    = 0
      size_x                 = 24
      size_y                 = 2
      parameter_mappings     = []
      series                 = []
      visualization_settings = { virtual_card = { name = null, dataset_query = {}, display = "text", visualization_settings = {} }, text = local.screener_epoch_note }
    }] : [],
    var.bigquery_enabled ? [
      {
        # Small scalar: Completion Time (approx. median) — mirror tenant layout
        card_id                = tonumber(metabase_card.global_screener_completion_time[0].id)
        dashboard_tab_id       = 4
        row                    = 2
        col                    = 0
        size_x                 = 6
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_macro_funnel[0].id)
        dashboard_tab_id       = 4
        row                    = 6
        col                    = 0
        size_x                 = 24
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        # Sessions-per-screener distribution, directly below the conversion funnel.
        card_id                = tonumber(metabase_card.global_screener_sessions_per_screener[0].id)
        dashboard_tab_id       = 4
        row                    = 14
        col                    = 0
        size_x                 = 24
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        # Header & footer chrome nav (left) + language distribution (right)
        card_id                = tonumber(metabase_card.global_screener_chrome_nav[0].id)
        dashboard_tab_id       = 4
        row                    = 22
        col                    = 0
        size_x                 = 12
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_language_distribution[0].id)
        dashboard_tab_id       = 4
        row                    = 22
        col                    = 12
        size_x                 = 12
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_social_clicks[0].id)
        dashboard_tab_id       = 4
        row                    = 30
        col                    = 0
        size_x                 = 12
        size_y                 = 6
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_footer_feedback_share[0].id)
        dashboard_tab_id       = 4
        row                    = 30
        col                    = 12
        size_x                 = 12
        size_y                 = 6
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
    ] : [],
    # -------------------------------------------------------------------------
    # Tab 5: Form Journey (all-states screener)
    # Mirrors tenant_dashboard_screener_form_journey_layout grid positions.
    # -------------------------------------------------------------------------
    var.bigquery_enabled ? [{
      card_id                = null
      dashboard_tab_id       = 5
      row                    = 0
      col                    = 0
      size_x                 = 24
      size_y                 = 2
      parameter_mappings     = []
      series                 = []
      visualization_settings = { virtual_card = { name = null, dataset_query = {}, display = "text", visualization_settings = {} }, text = local.screener_epoch_note }
    }] : [],
    var.bigquery_enabled ? [
      {
        card_id                = tonumber(metabase_card.global_screener_step_funnel[0].id)
        dashboard_tab_id       = 5
        row                    = 2
        col                    = 0
        size_x                 = 24
        size_y                 = 12
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        # Back Nav + Help Clicks share a row; Form Errors (full-width) sits below.
        card_id                = tonumber(metabase_card.global_screener_back_nav_by_step[0].id)
        dashboard_tab_id       = 5
        row                    = 18
        col                    = 0
        size_x                 = 12
        size_y                 = 9
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_help_by_topic[0].id)
        dashboard_tab_id       = 5
        row                    = 18
        col                    = 12
        size_x                 = 12
        size_y                 = 9
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_errors_by_step[0].id)
        dashboard_tab_id       = 5
        row                    = 27
        col                    = 0
        size_x                 = 24
        size_y                 = 9
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_errors_detail[0].id)
        dashboard_tab_id       = 5
        row                    = 36
        col                    = 0
        size_x                 = 24
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      # Disclaimer link clicks — row 44, above household (row 52), mirroring the
      # screener flow where the disclaimer (step 2) precedes Household.
      {
        card_id                = tonumber(metabase_card.global_screener_public_charge_click_rate[0].id)
        dashboard_tab_id       = 5
        row                    = 44
        col                    = 0
        size_x                 = 12
        size_y                 = 6
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_income_source_engagement[0].id)
        dashboard_tab_id       = 5
        row                    = 52
        col                    = 0
        size_x                 = 12
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_household_member_engagement[0].id)
        dashboard_tab_id       = 5
        row                    = 52
        col                    = 12
        size_x                 = 12
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      # confirmation-page edits + sign-up consent
      {
        card_id                = tonumber(metabase_card.global_screener_confirmation_edits[0].id)
        dashboard_tab_id       = 5
        row                    = 60
        col                    = 0
        size_x                 = 12
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_signup_consent[0].id)
        dashboard_tab_id       = 5
        row                    = 60
        col                    = 12
        size_x                 = 12
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
    ] : [],
    # -------------------------------------------------------------------------
    # Tab 6: Results Page Activity (all-states screener)
    # Mirrors tenant_dashboard_screener_results_layout grid positions.
    # -------------------------------------------------------------------------
    var.bigquery_enabled ? [{
      card_id                = null
      dashboard_tab_id       = 6
      row                    = 0
      col                    = 0
      size_x                 = 24
      size_y                 = 2
      parameter_mappings     = []
      series                 = []
      visualization_settings = { virtual_card = { name = null, dataset_query = {}, display = "text", visualization_settings = {} }, text = local.screener_epoch_note }
    }] : [],
    var.bigquery_enabled ? [
      # ── (1) OVERVIEW: four outcome scalars in a row (6-wide each) ─────────
      # Results Viewed, % Eligible, Results Error Rate %, Back to Screener.
      {
        card_id                = tonumber(metabase_card.global_screener_results_viewed[0].id)
        dashboard_tab_id       = 6
        row                    = 2
        col                    = 0
        size_x                 = 6
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_results_pct_eligible[0].id)
        dashboard_tab_id       = 6
        row                    = 2
        col                    = 6
        size_x                 = 6
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_results_error_rate[0].id)
        dashboard_tab_id       = 6
        row                    = 2
        col                    = 12
        size_x                 = 6
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_back_to_screener[0].id)
        dashboard_tab_id       = 6
        row                    = 2
        col                    = 18
        size_x                 = 6
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_results_revisits[0].id)
        dashboard_tab_id       = 6
        row                    = 6
        col                    = 0
        size_x                 = 12
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_scroll_depth[0].id)
        dashboard_tab_id       = 6
        row                    = 6
        col                    = 12
        size_x                 = 12
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      # ── (2) PROGRAMS: two row charts full width, then conversion table ──
      {
        card_id                = tonumber(metabase_card.global_screener_program_most_shown[0].id)
        dashboard_tab_id       = 6
        row                    = 14
        col                    = 0
        size_x                 = 24
        size_y                 = 10
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_program_engagement[0].id)
        dashboard_tab_id       = 6
        row                    = 24
        col                    = 0
        size_x                 = 24
        size_y                 = 10
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_program_conversion[0].id)
        dashboard_tab_id       = 6
        row                    = 34
        col                    = 0
        size_x                 = 24
        size_y                 = 10
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      # ── (3) RESULTS-PAGE ENGAGEMENT (4 scalars, % of results viewers) ──────
      # Citizenship Filter, Opened Additional Resources, Additional Resources Edited,
      # Clicked More Help? (last). 6-wide each. (Back to Screener is in the top row.)
      {
        card_id                = tonumber(metabase_card.global_screener_filter_usage[0].id)
        dashboard_tab_id       = 6
        row                    = 44
        col                    = 0
        size_x                 = 6
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_resources_tab_engagement[0].id)
        dashboard_tab_id       = 6
        row                    = 44
        col                    = 6
        size_x                 = 6
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_additional_resources_edits[0].id)
        dashboard_tab_id       = 6
        row                    = 44
        col                    = 12
        size_x                 = 6
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_get_help_clicks[0].id)
        dashboard_tab_id       = 6
        row                    = 44
        col                    = 18
        size_x                 = 6
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      # Avg-per-engaged-session intensity row — directly below the reach row, same order.
      {
        card_id                = tonumber(metabase_card.global_screener_filter_usage_avg[0].id)
        dashboard_tab_id       = 6
        row                    = 48
        col                    = 0
        size_x                 = 6
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_resources_tab_avg[0].id)
        dashboard_tab_id       = 6
        row                    = 48
        col                    = 6
        size_x                 = 6
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_additional_resources_edits_avg[0].id)
        dashboard_tab_id       = 6
        row                    = 48
        col                    = 12
        size_x                 = 6
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_more_help_avg[0].id)
        dashboard_tab_id       = 6
        row                    = 48
        col                    = 18
        size_x                 = 6
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      # ── (4) ADDITIONAL RESOURCES section ──────────────────────────────────
      # Full-width, tall grouped bar (top 20 resources × more-info/website/phone);
      # replaces the old side-by-side Top Resources + Engagement pair.
      {
        card_id                = tonumber(metabase_card.global_screener_resource_engagement[0].id)
        dashboard_tab_id       = 6
        row                    = 52
        col                    = 0
        size_x                 = 24
        size_y                 = 15
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      # Navigator engagement — full width (one bar per program × navigator).
      {
        card_id                = tonumber(metabase_card.global_screener_navigator_engagement[0].id)
        dashboard_tab_id       = 6
        row                    = 67
        col                    = 0
        size_x                 = 24
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      # Document Downloads + More-help resource clicks (gap #7), each full width.
      {
        card_id                = tonumber(metabase_card.global_screener_document_downloads[0].id)
        dashboard_tab_id       = 6
        row                    = 75
        col                    = 0
        size_x                 = 24
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_more_help_resources[0].id)
        dashboard_tab_id       = 6
        row                    = 83
        col                    = 0
        size_x                 = 24
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      # ── (5) FEEDBACK ──────────────────────────────────────────────────────
      {
        card_id                = tonumber(metabase_card.global_screener_nps_distribution[0].id)
        dashboard_tab_id       = 6
        row                    = 91
        col                    = 0
        size_x                 = 16
        size_y                 = 8
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_nps_engagement[0].id)
        dashboard_tab_id       = 6
        row                    = 91
        col                    = 16
        size_x                 = 8
        size_y                 = 4
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
    ] : [],
    # -------------------------------------------------------------------------
    # Tab 7: Sharing & Saving (all-states screener)
    # Mirrors tenant_dashboard_screener_sharing_saving_layout grid positions.
    # -------------------------------------------------------------------------
    var.bigquery_enabled ? [{
      card_id                = null
      dashboard_tab_id       = 7
      row                    = 0
      col                    = 0
      size_x                 = 24
      size_y                 = 2
      parameter_mappings     = []
      series                 = []
      visualization_settings = { virtual_card = { name = null, dataset_query = {}, display = "text", visualization_settings = {} }, text = local.screener_epoch_note }
    }] : [],
    var.bigquery_enabled ? [
      {
        card_id                = tonumber(metabase_card.global_screener_share_funnel_popup[0].id)
        dashboard_tab_id       = 7
        row                    = 2
        col                    = 0
        size_x                 = 12
        size_y                 = 6
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_share_funnel_footer[0].id)
        dashboard_tab_id       = 7
        row                    = 2
        col                    = 12
        size_x                 = 12
        size_y                 = 6
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_shares_by_channel[0].id)
        dashboard_tab_id       = 7
        row                    = 8
        col                    = 0
        size_x                 = 24
        size_y                 = 6
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_save_funnel[0].id)
        dashboard_tab_id       = 7
        row                    = 14
        col                    = 0
        size_x                 = 12
        size_y                 = 6
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
      {
        card_id                = tonumber(metabase_card.global_screener_saves_by_channel[0].id)
        dashboard_tab_id       = 7
        row                    = 14
        col                    = 12
        size_x                 = 12
        size_y                 = 6
        parameter_mappings     = []
        series                 = []
        visualization_settings = {}
      },
    ] : [],
  )
}

# Tenant-specific dashboards
resource "metabase_dashboard" "tenant_analytics" {
  for_each = var.tenants

  name                = "${each.value.display_name} Dashboard"
  description         = "Main ${each.value.display_name} white label dashboard"
  collection_id       = tonumber(local.tenant_collection_map[each.key].id)
  collection_position = 1

  parameters_json = jsonencode(concat(
    (
      local.tenant_has_tab[each.key]["households"] ||
      local.tenant_has_tab[each.key]["benefits_needs"]
      ) ? [
      {
        id                 = "partner_filter"
        name               = "Partner"
        slug               = "partner"
        type               = "string/="
        sectionId          = "string"
        values_query_type  = "list"
        values_source_type = "card"
        values_source_config = {
          card_id     = tonumber(metabase_card.tenant_partner_values[each.key].id)
          value_field = ["field", "partner", { "base-type" = "type/Text" }]
        }
      },
      {
        id                 = "county_filter"
        name               = "County"
        slug               = "county"
        type               = "string/="
        sectionId          = "string"
        values_query_type  = "list"
        values_source_type = "card"
        values_source_config = {
          card_id     = tonumber(metabase_card.tenant_county_values[each.key].id)
          value_field = ["field", "county", { "base-type" = "type/Text" }]
        }
      }
    ] : [],
    true ? [
      {
        id        = "date_range_filter"
        name      = "Date Range"
        slug      = "date_range"
        type      = "date/all-options"
        sectionId = "date"
      }
    ] : [],

    # Heat Pump Journey (tab 11) income quick filter — CESN only. Kept in its own
    # conditional element because it is the only parameter here carrying a
    # `default`, and a tuple mixing object shapes cannot unify with the empty
    # false branch.
    #
    # The partner's default view is "below 200% FPL". That spans the "Below 100%"
    # and "100-200%" bands, so the single-select band filter below cannot express
    # it. Backed by is_below_200_fpl on the bridge and defaulted ON, so the tab
    # opens on the target population.
    local.tenant_has_tab[each.key]["heat_pump_energy_journey"] ? [
      {
        id                 = "hp_below_200_filter"
        name               = "Income Quick Filter"
        slug               = "below_200"
        type               = "string/="
        sectionId          = "string"
        default            = ["Below 200% FPL"]
        values_query_type  = "list"
        values_source_type = "static-list"
        values_source_config = {
          values = ["Below 200% FPL"]
        }
      }
    ] : [],

    # Heat Pump Journey (tab 11) segmentation filters — CESN only, since it is the
    # only tenant with the tab. Static value lists: the bands and rollups are fixed
    # by the partner, so a values-source card would be a query per dropdown for no
    # benefit. Region rollups OVERLAP by design (a Pueblo household is both
    # Southern and Front Range), so these scope cards but must never be rendered
    # as a share of total.
    local.tenant_has_tab[each.key]["heat_pump_energy_journey"] ? [
      {
        id                 = "hp_income_band_filter"
        name               = "Income Band"
        slug               = "income_band"
        type               = "string/="
        sectionId          = "string"
        values_query_type  = "list"
        values_source_type = "static-list"
        values_source_config = {
          values = ["Below 100% FPL", "100–200% FPL", "Above 200% FPL", "No income on record"]
        }
      },
      {
        id                 = "hp_region_filter"
        name               = "Region"
        slug               = "region"
        type               = "string/="
        sectionId          = "string"
        values_query_type  = "list"
        values_source_type = "static-list"
        values_source_config = {
          # The last entry is a real stored value — a county the seed does not
          # match is written as ",No county on record,". Without it in the list that cohort
          # cannot be selected or inspected. The partner asked for the two
          # unknown buckets to be labelled explicitly rather than just "Unknown";
          # they are worded per filter because a screening can have a known
          # income and an unmatched county, or the reverse.
          values = ["DRCOG", "Front Range", "Western Slope", "Southern", "Eastern Plains", "Other Colorado", "No county on record"]
        }
      },
      {
        id                 = "hp_utility_filter"
        name               = "Utility"
        slug               = "utility"
        type               = "string/="
        sectionId          = "string"
        values_query_type  = "list"
        values_source_type = "static-list"
        values_source_config = {
          values = ["Xcel"]
        }
      }
    ] : [],

    # UTM filters — tenants with has_utm_filters
    local.tenant_features[each.key].has_utm_filters ? [
      {
        id                 = "utm_campaign_filter"
        name               = "UTM Campaign"
        slug               = "utm_campaign"
        type               = "string/="
        sectionId          = "string"
        values_query_type  = "list"
        values_source_type = "card"
        values_source_config = {
          card_id     = tonumber(metabase_card.tenant_utm_campaign_values[each.key].id)
          value_field = ["field", "utm_campaign", { "base-type" = "type/Text" }]
        }
      },
      {
        id                 = "utm_medium_filter"
        name               = "UTM Medium"
        slug               = "utm_medium"
        type               = "string/="
        sectionId          = "string"
        values_query_type  = "list"
        values_source_type = "card"
        values_source_config = {
          card_id     = tonumber(metabase_card.tenant_utm_medium_values[each.key].id)
          value_field = ["field", "utm_medium", { "base-type" = "type/Text" }]
        }
      },
      {
        id                 = "utm_source_filter"
        name               = "UTM Source"
        slug               = "utm_source"
        type               = "string/="
        sectionId          = "string"
        values_query_type  = "list"
        values_source_type = "card"
        values_source_config = {
          card_id     = tonumber(metabase_card.tenant_utm_source_values[each.key].id)
          value_field = ["field", "utm_source", { "base-type" = "type/Text" }]
        }
      }
    ] : [],

    # Start/End date filters — shown for tenants with the screener Overview tab
    # (these params are mapped onto every date-filtered screener analytics card).
    # Using plain date variables instead of field filters to avoid the Metabase BigQuery
    # driver bug that generates `schema.table`.column references BigQuery can't parse.
    local.tenant_has_tab[each.key]["screener_overview"] && var.bigquery_enabled ? [
      {
        id        = "ga_start_date_filter"
        name      = "Start Date"
        slug      = "start_date"
        type      = "date/single"
        sectionId = "date"
      },
      {
        id        = "ga_end_date_filter"
        name      = "End Date"
        slug      = "end_date"
        type      = "date/single"
        sectionId = "date"
      }
    ] : []
  ))

  tabs_json = jsonencode([
    for tab_key in local.tenant_tabs[each.key] : local.all_tabs[each.key][tab_key]
  ])

  # The flovouin provider fails an apply with "inconsistent result" unless the
  # cards_json array is already ordered the way Metabase returns it: by
  # dashboard_tab_id, then row, then col. Rather than hand-order every layout
  # block (which drifts as cards move), assemble the cards unsorted and sort here.
  #
  # sort() is lexicographic on strings, so each card becomes one zero-padded key
  # "tab|row|col|i". All fields share the same width so no field can bleed into
  # the next as values grow. The trailing original index makes the order total
  # (no ties) and carries each card's position: it is the LAST field, so the
  # split index below must stay in sync with the field count in the format string.
  cards_json = jsonencode([
    for entry in sort([
      for i, c in local.tenant_analytics_cards[each.key] :
      format("%05d|%05d|%05d|%05d", c.dashboard_tab_id, c.row, c.col, i)
    ]) :
    local.tenant_analytics_cards[each.key][tonumber(element(split("|", entry), length(split("|", entry)) - 1))]
  ])
}

locals {
  # Cards per tenant, assembled unsorted; the resource above sorts them into the
  # (tab, row, col) order Metabase returns. Looping over synthetic { key = k }
  # objects lets the layout blocks keep using each.key unchanged.
  tenant_analytics_cards = {
    for each in [for k in keys(var.tenants) : { key = k }] : each.key => concat(
      # Tab 2: Overall Performance
      # Two for-loop flattens avoid Terraform's static ternary type-check
      flatten([for k in [each.key] : flatten(concat(
        # One-row layout for has_total_individuals states: the 6 original scorecards
        # shrink to equal width (3 each = 18 cols), and Total Individuals fills the
        # rest (6 cols) at the end of the row. Assumes has_tax_credits is also true.
        local.tenant_features[each.key].has_total_individuals ? [
          for c in [
            { id = metabase_card.tenant_completed_screeners[each.key].id, col = 0, w = 3 },
            { id = metabase_card.tenant_qualified_for_benefits_pct[each.key].id, col = 3, w = 3 },
            { id = metabase_card.tenant_median_annual_benefits[each.key].id, col = 6, w = 3 },
            { id = metabase_card.tenant_median_monthly_benefits[each.key].id, col = 9, w = 3 },
            { id = metabase_card.tenant_qualified_for_tax_creds_pct[each.key].id, col = 12, w = 3 },
            { id = metabase_card.tenant_median_annual_tax_credits[each.key].id, col = 15, w = 3 },
            { id = metabase_card.tenant_total_individuals[each.key].id, col = 18, w = 6 },
            ] : {
            card_id          = tonumber(c.id)
            dashboard_tab_id = 2
            row              = 0
            col              = c.col
            size_x           = c.w
            size_y           = 4
            parameter_mappings = concat(
              [
                { parameter_id = "date_range_filter", card_id = tonumber(c.id), target = ["dimension", ["template-tag", "submission_date"]] },
                { parameter_id = "partner_filter", card_id = tonumber(c.id), target = ["dimension", ["template-tag", "partner"]] },
                { parameter_id = "county_filter", card_id = tonumber(c.id), target = ["dimension", ["template-tag", "county"]] }
              ],
              local.tenant_features[each.key].has_utm_filters ? [
                { parameter_id = "utm_campaign_filter", card_id = tonumber(c.id), target = ["dimension", ["template-tag", "utm_campaign"]] },
                { parameter_id = "utm_medium_filter", card_id = tonumber(c.id), target = ["dimension", ["template-tag", "utm_medium"]] },
                { parameter_id = "utm_source_filter", card_id = tonumber(c.id), target = ["dimension", ["template-tag", "utm_source"]] }
              ] : []
            )
            series                 = []
            visualization_settings = {}
          }
        ] : [],
        # Row 0: Performance scorecards
        local.tenant_features[each.key].has_total_individuals ? [] : [
          {
            card_id          = tonumber(metabase_card.tenant_completed_screeners[each.key].id)
            dashboard_tab_id = 2
            row              = 0
            col              = 0
            size_x           = local.alltime_scorecard_width[each.key]
            size_y           = 4
            parameter_mappings = concat(
              [
                {
                  parameter_id = "date_range_filter"
                  card_id      = tonumber(metabase_card.tenant_completed_screeners[each.key].id)
                  target       = ["dimension", ["template-tag", "submission_date"]]
                },
                {
                  parameter_id = "partner_filter"
                  card_id      = tonumber(metabase_card.tenant_completed_screeners[each.key].id)
                  target       = ["dimension", ["template-tag", "partner"]]
                },
                {
                  parameter_id = "county_filter"
                  card_id      = tonumber(metabase_card.tenant_completed_screeners[each.key].id)
                  target       = ["dimension", ["template-tag", "county"]]
                }
              ],
              local.tenant_features[each.key].has_utm_filters ? [
                { parameter_id = "utm_campaign_filter", card_id = tonumber(metabase_card.tenant_completed_screeners[each.key].id), target = ["dimension", ["template-tag", "utm_campaign"]] },
                { parameter_id = "utm_medium_filter", card_id = tonumber(metabase_card.tenant_completed_screeners[each.key].id), target = ["dimension", ["template-tag", "utm_medium"]] },
                { parameter_id = "utm_source_filter", card_id = tonumber(metabase_card.tenant_completed_screeners[each.key].id), target = ["dimension", ["template-tag", "utm_source"]] }
              ] : []
            )
            series                 = []
            visualization_settings = {}
          },
          {
            card_id          = tonumber(metabase_card.tenant_qualified_for_benefits_pct[each.key].id)
            dashboard_tab_id = 2
            row              = 0
            col              = local.alltime_scorecard_width[each.key] * 1
            size_x           = local.alltime_scorecard_width[each.key]
            size_y           = 4
            parameter_mappings = concat(
              [
                {
                  parameter_id = "date_range_filter"
                  card_id      = tonumber(metabase_card.tenant_qualified_for_benefits_pct[each.key].id)
                  target       = ["dimension", ["template-tag", "submission_date"]]
                },
                {
                  parameter_id = "partner_filter"
                  card_id      = tonumber(metabase_card.tenant_qualified_for_benefits_pct[each.key].id)
                  target       = ["dimension", ["template-tag", "partner"]]
                },
                {
                  parameter_id = "county_filter"
                  card_id      = tonumber(metabase_card.tenant_qualified_for_benefits_pct[each.key].id)
                  target       = ["dimension", ["template-tag", "county"]]
                }
              ],
              local.tenant_features[each.key].has_utm_filters ? [
                { parameter_id = "utm_campaign_filter", card_id = tonumber(metabase_card.tenant_qualified_for_benefits_pct[each.key].id), target = ["dimension", ["template-tag", "utm_campaign"]] },
                { parameter_id = "utm_medium_filter", card_id = tonumber(metabase_card.tenant_qualified_for_benefits_pct[each.key].id), target = ["dimension", ["template-tag", "utm_medium"]] },
                { parameter_id = "utm_source_filter", card_id = tonumber(metabase_card.tenant_qualified_for_benefits_pct[each.key].id), target = ["dimension", ["template-tag", "utm_source"]] }
              ] : []
            )
            series                 = []
            visualization_settings = {}
          },
          {
            card_id          = tonumber(metabase_card.tenant_median_annual_benefits[each.key].id)
            dashboard_tab_id = 2
            row              = 0
            col              = local.alltime_scorecard_width[each.key] * 2
            size_x           = local.alltime_scorecard_width[each.key]
            size_y           = 4
            parameter_mappings = concat(
              [
                {
                  parameter_id = "date_range_filter"
                  card_id      = tonumber(metabase_card.tenant_median_annual_benefits[each.key].id)
                  target       = ["dimension", ["template-tag", "submission_date"]]
                },
                {
                  parameter_id = "partner_filter"
                  card_id      = tonumber(metabase_card.tenant_median_annual_benefits[each.key].id)
                  target       = ["dimension", ["template-tag", "partner"]]
                },
                {
                  parameter_id = "county_filter"
                  card_id      = tonumber(metabase_card.tenant_median_annual_benefits[each.key].id)
                  target       = ["dimension", ["template-tag", "county"]]
                }
              ],
              local.tenant_features[each.key].has_utm_filters ? [
                { parameter_id = "utm_campaign_filter", card_id = tonumber(metabase_card.tenant_median_annual_benefits[each.key].id), target = ["dimension", ["template-tag", "utm_campaign"]] },
                { parameter_id = "utm_medium_filter", card_id = tonumber(metabase_card.tenant_median_annual_benefits[each.key].id), target = ["dimension", ["template-tag", "utm_medium"]] },
                { parameter_id = "utm_source_filter", card_id = tonumber(metabase_card.tenant_median_annual_benefits[each.key].id), target = ["dimension", ["template-tag", "utm_source"]] }
              ] : []
            )
            series                 = []
            visualization_settings = {}
          },
          {
            card_id          = tonumber(metabase_card.tenant_median_monthly_benefits[each.key].id)
            dashboard_tab_id = 2
            row              = 0
            col              = local.alltime_scorecard_width[each.key] * 3
            size_x           = local.alltime_scorecard_width[each.key]
            size_y           = 4
            parameter_mappings = concat(
              [
                {
                  parameter_id = "date_range_filter"
                  card_id      = tonumber(metabase_card.tenant_median_monthly_benefits[each.key].id)
                  target       = ["dimension", ["template-tag", "submission_date"]]
                },
                {
                  parameter_id = "partner_filter"
                  card_id      = tonumber(metabase_card.tenant_median_monthly_benefits[each.key].id)
                  target       = ["dimension", ["template-tag", "partner"]]
                },
                {
                  parameter_id = "county_filter"
                  card_id      = tonumber(metabase_card.tenant_median_monthly_benefits[each.key].id)
                  target       = ["dimension", ["template-tag", "county"]]
                }
              ],
              local.tenant_features[each.key].has_utm_filters ? [
                { parameter_id = "utm_campaign_filter", card_id = tonumber(metabase_card.tenant_median_monthly_benefits[each.key].id), target = ["dimension", ["template-tag", "utm_campaign"]] },
                { parameter_id = "utm_medium_filter", card_id = tonumber(metabase_card.tenant_median_monthly_benefits[each.key].id), target = ["dimension", ["template-tag", "utm_medium"]] },
                { parameter_id = "utm_source_filter", card_id = tonumber(metabase_card.tenant_median_monthly_benefits[each.key].id), target = ["dimension", ["template-tag", "utm_source"]] }
              ] : []
            )
            series                 = []
            visualization_settings = {}
          },
        ],
        # Tax credit cards — hidden for tenants that don't collect tax credit data
        local.tenant_features[each.key].has_tax_credits && !local.tenant_features[each.key].has_total_individuals ? [
          {
            card_id          = tonumber(metabase_card.tenant_qualified_for_tax_creds_pct[each.key].id)
            dashboard_tab_id = 2
            row              = 0
            col              = local.alltime_scorecard_width[each.key] * 4
            size_x           = local.alltime_scorecard_width[each.key]
            size_y           = 4
            parameter_mappings = concat(
              [
                {
                  parameter_id = "date_range_filter"
                  card_id      = tonumber(metabase_card.tenant_qualified_for_tax_creds_pct[each.key].id)
                  target       = ["dimension", ["template-tag", "submission_date"]]
                },
                {
                  parameter_id = "partner_filter"
                  card_id      = tonumber(metabase_card.tenant_qualified_for_tax_creds_pct[each.key].id)
                  target       = ["dimension", ["template-tag", "partner"]]
                },
                {
                  parameter_id = "county_filter"
                  card_id      = tonumber(metabase_card.tenant_qualified_for_tax_creds_pct[each.key].id)
                  target       = ["dimension", ["template-tag", "county"]]
                }
              ],
              local.tenant_features[each.key].has_utm_filters ? [
                { parameter_id = "utm_campaign_filter", card_id = tonumber(metabase_card.tenant_qualified_for_tax_creds_pct[each.key].id), target = ["dimension", ["template-tag", "utm_campaign"]] },
                { parameter_id = "utm_medium_filter", card_id = tonumber(metabase_card.tenant_qualified_for_tax_creds_pct[each.key].id), target = ["dimension", ["template-tag", "utm_medium"]] },
                { parameter_id = "utm_source_filter", card_id = tonumber(metabase_card.tenant_qualified_for_tax_creds_pct[each.key].id), target = ["dimension", ["template-tag", "utm_source"]] }
              ] : []
            )
            series                 = []
            visualization_settings = {}
          },
        ] : [],
        local.tenant_features[each.key].has_tax_credits && !local.tenant_features[each.key].has_total_individuals ? [
          {
            card_id          = tonumber(metabase_card.tenant_median_annual_tax_credits[each.key].id)
            dashboard_tab_id = 2
            row              = 0
            col              = local.alltime_scorecard_width[each.key] * 5
            size_x           = local.alltime_scorecard_width[each.key]
            size_y           = 4
            parameter_mappings = concat(
              [
                {
                  parameter_id = "date_range_filter"
                  card_id      = tonumber(metabase_card.tenant_median_annual_tax_credits[each.key].id)
                  target       = ["dimension", ["template-tag", "submission_date"]]
                },
                {
                  parameter_id = "partner_filter"
                  card_id      = tonumber(metabase_card.tenant_median_annual_tax_credits[each.key].id)
                  target       = ["dimension", ["template-tag", "partner"]]
                },
                {
                  parameter_id = "county_filter"
                  card_id      = tonumber(metabase_card.tenant_median_annual_tax_credits[each.key].id)
                  target       = ["dimension", ["template-tag", "county"]]
                }
              ],
              local.tenant_features[each.key].has_utm_filters ? [
                { parameter_id = "utm_campaign_filter", card_id = tonumber(metabase_card.tenant_median_annual_tax_credits[each.key].id), target = ["dimension", ["template-tag", "utm_campaign"]] },
                { parameter_id = "utm_medium_filter", card_id = tonumber(metabase_card.tenant_median_annual_tax_credits[each.key].id), target = ["dimension", ["template-tag", "utm_medium"]] },
                { parameter_id = "utm_source_filter", card_id = tonumber(metabase_card.tenant_median_annual_tax_credits[each.key].id), target = ["dimension", ["template-tag", "utm_source"]] }
              ] : []
            )
            series                 = []
            visualization_settings = {}
          },
        ] : [],
        # Row 4: Summary metrics — TI (col 0) | Non-Tax (col 4) | Tax (col 8) | Total Benefits (col 12, 8×4) | Note (col 20).
        local.tenant_features[each.key].has_summary_metrics ? [
          {
            card_id          = tonumber(metabase_card.tenant_total_individuals[each.key].id)
            dashboard_tab_id = 2
            row              = 4
            col              = 0
            size_x           = local.alltime_scorecard_width[each.key]
            size_y           = 4
            parameter_mappings = concat(
              [
                {
                  parameter_id = "date_range_filter"
                  card_id      = tonumber(metabase_card.tenant_total_individuals[each.key].id)
                  target       = ["dimension", ["template-tag", "submission_date"]]
                },
                {
                  parameter_id = "partner_filter"
                  card_id      = tonumber(metabase_card.tenant_total_individuals[each.key].id)
                  target       = ["dimension", ["template-tag", "partner"]]
                },
                {
                  parameter_id = "county_filter"
                  card_id      = tonumber(metabase_card.tenant_total_individuals[each.key].id)
                  target       = ["dimension", ["template-tag", "county"]]
                }
              ],
              local.tenant_features[each.key].has_utm_filters ? [
                { parameter_id = "utm_campaign_filter", card_id = tonumber(metabase_card.tenant_total_individuals[each.key].id), target = ["dimension", ["template-tag", "utm_campaign"]] },
                { parameter_id = "utm_medium_filter", card_id = tonumber(metabase_card.tenant_total_individuals[each.key].id), target = ["dimension", ["template-tag", "utm_medium"]] },
                { parameter_id = "utm_source_filter", card_id = tonumber(metabase_card.tenant_total_individuals[each.key].id), target = ["dimension", ["template-tag", "utm_source"]] }
              ] : []
            )
            series                 = []
            visualization_settings = {}
          },
          {
            card_id          = tonumber(metabase_card.tenant_total_non_tax_benefits[each.key].id)
            dashboard_tab_id = 2
            row              = 4
            col              = local.alltime_scorecard_width[each.key]
            size_x           = local.alltime_scorecard_width[each.key]
            size_y           = 4
            parameter_mappings = concat(
              [
                {
                  parameter_id = "date_range_filter"
                  card_id      = tonumber(metabase_card.tenant_total_non_tax_benefits[each.key].id)
                  target       = ["dimension", ["template-tag", "submission_date"]]
                },
                {
                  parameter_id = "partner_filter"
                  card_id      = tonumber(metabase_card.tenant_total_non_tax_benefits[each.key].id)
                  target       = ["dimension", ["template-tag", "partner"]]
                },
                {
                  parameter_id = "county_filter"
                  card_id      = tonumber(metabase_card.tenant_total_non_tax_benefits[each.key].id)
                  target       = ["dimension", ["template-tag", "county"]]
                }
              ],
              local.tenant_features[each.key].has_utm_filters ? [
                { parameter_id = "utm_campaign_filter", card_id = tonumber(metabase_card.tenant_total_non_tax_benefits[each.key].id), target = ["dimension", ["template-tag", "utm_campaign"]] },
                { parameter_id = "utm_medium_filter", card_id = tonumber(metabase_card.tenant_total_non_tax_benefits[each.key].id), target = ["dimension", ["template-tag", "utm_medium"]] },
                { parameter_id = "utm_source_filter", card_id = tonumber(metabase_card.tenant_total_non_tax_benefits[each.key].id), target = ["dimension", ["template-tag", "utm_source"]] }
              ] : []
            )
            series                 = []
            visualization_settings = {}
          },
        ] : [],
        local.tenant_features[each.key].has_summary_metrics && local.tenant_features[each.key].has_tax_credits ? [
          {
            card_id          = tonumber(metabase_card.tenant_total_tax_benefits[each.key].id)
            dashboard_tab_id = 2
            row              = 4
            col              = 8
            size_x           = 4
            size_y           = 4
            parameter_mappings = concat(
              [
                {
                  parameter_id = "date_range_filter"
                  card_id      = tonumber(metabase_card.tenant_total_tax_benefits[each.key].id)
                  target       = ["dimension", ["template-tag", "submission_date"]]
                },
                {
                  parameter_id = "partner_filter"
                  card_id      = tonumber(metabase_card.tenant_total_tax_benefits[each.key].id)
                  target       = ["dimension", ["template-tag", "partner"]]
                },
                {
                  parameter_id = "county_filter"
                  card_id      = tonumber(metabase_card.tenant_total_tax_benefits[each.key].id)
                  target       = ["dimension", ["template-tag", "county"]]
                }
              ],
              local.tenant_features[each.key].has_utm_filters ? [
                { parameter_id = "utm_campaign_filter", card_id = tonumber(metabase_card.tenant_total_tax_benefits[each.key].id), target = ["dimension", ["template-tag", "utm_campaign"]] },
                { parameter_id = "utm_medium_filter", card_id = tonumber(metabase_card.tenant_total_tax_benefits[each.key].id), target = ["dimension", ["template-tag", "utm_medium"]] },
                { parameter_id = "utm_source_filter", card_id = tonumber(metabase_card.tenant_total_tax_benefits[each.key].id), target = ["dimension", ["template-tag", "utm_source"]] }
              ] : []
            )
            series                 = []
            visualization_settings = {}
          },
        ] : [],
        local.tenant_features[each.key].has_summary_metrics && local.tenant_features[each.key].has_tax_credits ? [
          {
            card_id          = tonumber(metabase_card.tenant_total_benefits[each.key].id)
            dashboard_tab_id = 2
            row              = 4
            col              = 12
            size_x           = 8
            size_y           = 4
            parameter_mappings = concat(
              [
                {
                  parameter_id = "date_range_filter"
                  card_id      = tonumber(metabase_card.tenant_total_benefits[each.key].id)
                  target       = ["dimension", ["template-tag", "submission_date"]]
                },
                {
                  parameter_id = "partner_filter"
                  card_id      = tonumber(metabase_card.tenant_total_benefits[each.key].id)
                  target       = ["dimension", ["template-tag", "partner"]]
                },
                {
                  parameter_id = "county_filter"
                  card_id      = tonumber(metabase_card.tenant_total_benefits[each.key].id)
                  target       = ["dimension", ["template-tag", "county"]]
                }
              ],
              local.tenant_features[each.key].has_utm_filters ? [
                { parameter_id = "utm_campaign_filter", card_id = tonumber(metabase_card.tenant_total_benefits[each.key].id), target = ["dimension", ["template-tag", "utm_campaign"]] },
                { parameter_id = "utm_medium_filter", card_id = tonumber(metabase_card.tenant_total_benefits[each.key].id), target = ["dimension", ["template-tag", "utm_medium"]] },
                { parameter_id = "utm_source_filter", card_id = tonumber(metabase_card.tenant_total_benefits[each.key].id), target = ["dimension", ["template-tag", "utm_source"]] }
              ] : []
            )
            series                 = []
            visualization_settings = {}
          },
        ] : [],
        local.tenant_features[each.key].has_summary_metrics && local.tenant_features[each.key].has_tax_credits ? [
          {
            card_id            = null
            dashboard_tab_id   = 2
            row                = 4
            col                = 20
            size_x             = 4
            size_y             = 4
            parameter_mappings = []
            series             = []
            visualization_settings = {
              virtual_card = {
                name                   = null
                dataset_query          = {}
                display                = "text"
                visualization_settings = {}
              }
              text = local.summary_metrics_note
            }
          },
        ] : [],
        [
          {
            card_id          = tonumber(metabase_card.tenant_daily_screeners_7d[each.key].id)
            dashboard_tab_id = 2
            row              = local.tenant_features[each.key].has_summary_metrics ? 8 : 4
            col              = 0
            size_x           = 24
            size_y           = 6
            parameter_mappings = concat(
              [
                {
                  parameter_id = "date_range_filter"
                  card_id      = tonumber(metabase_card.tenant_daily_screeners_7d[each.key].id)
                  target       = ["dimension", ["template-tag", "submission_date"]]
                },
                {
                  parameter_id = "partner_filter"
                  card_id      = tonumber(metabase_card.tenant_daily_screeners_7d[each.key].id)
                  target       = ["dimension", ["template-tag", "partner"]]
                },
                {
                  parameter_id = "county_filter"
                  card_id      = tonumber(metabase_card.tenant_daily_screeners_7d[each.key].id)
                  target       = ["dimension", ["template-tag", "county"]]
                }
              ],
              local.tenant_features[each.key].has_utm_filters ? [
                { parameter_id = "utm_campaign_filter", card_id = tonumber(metabase_card.tenant_daily_screeners_7d[each.key].id), target = ["dimension", ["template-tag", "utm_campaign"]] },
                { parameter_id = "utm_medium_filter", card_id = tonumber(metabase_card.tenant_daily_screeners_7d[each.key].id), target = ["dimension", ["template-tag", "utm_medium"]] },
                { parameter_id = "utm_source_filter", card_id = tonumber(metabase_card.tenant_daily_screeners_7d[each.key].id), target = ["dimension", ["template-tag", "utm_source"]] }
              ] : []
            )
            series                 = []
            visualization_settings = {}
          },
        ],
        # Top Partners chart — hidden for tenants that don't track partners
        local.tenant_features[each.key].has_partners ? [
          {
            card_id          = tonumber(metabase_card.tenant_top_partners[each.key].id)
            dashboard_tab_id = 2
            row              = local.tenant_features[each.key].has_summary_metrics ? 14 : 10
            col              = 0
            size_x           = 12
            size_y           = 8
            parameter_mappings = concat(
              [
                {
                  parameter_id = "date_range_filter"
                  card_id      = tonumber(metabase_card.tenant_top_partners[each.key].id)
                  target       = ["dimension", ["template-tag", "submission_date"]]
                },
                {
                  parameter_id = "partner_filter"
                  card_id      = tonumber(metabase_card.tenant_top_partners[each.key].id)
                  target       = ["dimension", ["template-tag", "partner"]]
                },
                {
                  parameter_id = "county_filter"
                  card_id      = tonumber(metabase_card.tenant_top_partners[each.key].id)
                  target       = ["dimension", ["template-tag", "county"]]
                }
              ],
              local.tenant_features[each.key].has_utm_filters ? [
                { parameter_id = "utm_campaign_filter", card_id = tonumber(metabase_card.tenant_top_partners[each.key].id), target = ["dimension", ["template-tag", "utm_campaign"]] },
                { parameter_id = "utm_medium_filter", card_id = tonumber(metabase_card.tenant_top_partners[each.key].id), target = ["dimension", ["template-tag", "utm_medium"]] },
                { parameter_id = "utm_source_filter", card_id = tonumber(metabase_card.tenant_top_partners[each.key].id), target = ["dimension", ["template-tag", "utm_source"]] }
              ] : []
            )
            series                 = []
            visualization_settings = {}
          },
        ] : [],
        [
          {
            card_id          = tonumber(metabase_card.tenant_top_counties[each.key].id)
            dashboard_tab_id = 2
            row              = local.tenant_features[each.key].has_summary_metrics ? 14 : 10
            col              = local.tenant_features[each.key].has_partners ? 12 : 0
            size_x           = local.tenant_features[each.key].has_partners ? 12 : 24
            size_y           = 8
            parameter_mappings = concat(
              [
                {
                  parameter_id = "date_range_filter"
                  card_id      = tonumber(metabase_card.tenant_top_counties[each.key].id)
                  target       = ["dimension", ["template-tag", "submission_date"]]
                },
                {
                  parameter_id = "partner_filter"
                  card_id      = tonumber(metabase_card.tenant_top_counties[each.key].id)
                  target       = ["dimension", ["template-tag", "partner"]]
                },
                {
                  parameter_id = "county_filter"
                  card_id      = tonumber(metabase_card.tenant_top_counties[each.key].id)
                  target       = ["dimension", ["template-tag", "county"]]
                }
              ],
              local.tenant_features[each.key].has_utm_filters ? [
                { parameter_id = "utm_campaign_filter", card_id = tonumber(metabase_card.tenant_top_counties[each.key].id), target = ["dimension", ["template-tag", "utm_campaign"]] },
                { parameter_id = "utm_medium_filter", card_id = tonumber(metabase_card.tenant_top_counties[each.key].id), target = ["dimension", ["template-tag", "utm_medium"]] },
                { parameter_id = "utm_source_filter", card_id = tonumber(metabase_card.tenant_top_counties[each.key].id), target = ["dimension", ["template-tag", "utm_source"]] }
              ] : []
            )
            series                 = []
            visualization_settings = {}
          },
        ],
      )) if local.tenant_has_tab[k]["households"]]),
      # Tab 2: fallback for tenants without the households tab
      flatten([for k in [each.key] : [
        {
          card_id                = tonumber(metabase_card.tenant_screen_count[k].id)
          dashboard_tab_id       = 2
          row                    = 0
          col                    = 0
          size_x                 = 6
          size_y                 = 4
          parameter_mappings     = []
          series                 = []
          visualization_settings = {}
        }
      ] if !local.tenant_has_tab[k]["households"]]),
      # Tab 3: Households (flatten+for avoids the conditional type mismatch
      # between the mixed text/data tuple and an empty list)
      flatten([for k in [each.key] : local.tenant_dashboard_households_data_layout[k] if local.tenant_has_tab[k]["households"]]),
      # Tab 5: Benefits & Immediate Needs (all tenants)
      local.tenant_dashboard_benefits_needs_layout[each.key],
      # Tab 6: Homeowners vs Renters (CESN only)
      flatten([for k in [each.key] : local.tenant_dashboard_cesn_hvr_layout if local.tenant_has_tab[k]["cesn_homeowners_vs_renters"]]),
      # Each screener tab: its epoch note (row 0, its own single-item list so the
      # text-card object type doesn't clash with the data-card tuple) immediately
      # before that tab's data layout, so the whole array stays tab-id-ascending —
      # what Metabase returns, and what the provider's consistency check requires.
      # Tab 7: Form Journey
      local.tenant_has_tab[each.key]["screener_form_journey"] ? [local.tenant_screener_epoch_note_card[7]] : [],
      local.tenant_has_tab[each.key]["screener_form_journey"] ? local.tenant_dashboard_screener_form_journey_layout[each.key] : [],
      # Tab 8: Results
      local.tenant_has_tab[each.key]["screener_results"] ? [local.tenant_screener_epoch_note_card[8]] : [],
      local.tenant_has_tab[each.key]["screener_results"] ? local.tenant_dashboard_screener_results_layout[each.key] : [],
      # Tab 9: Sharing & Saving
      local.tenant_has_tab[each.key]["screener_sharing_saving"] ? [local.tenant_screener_epoch_note_card[9]] : [],
      local.tenant_has_tab[each.key]["screener_sharing_saving"] ? local.tenant_dashboard_screener_sharing_saving_layout[each.key] : [],
      # Tab 10 (Overview): epoch note (row 0) then its data cards. Last in the array
      # (highest tab id) to keep the whole list tab-id-ascending; the note precedes
      # its layout so the tab itself stays row-ascending.
      local.tenant_has_tab[each.key]["screener_overview"] ? [local.tenant_screener_epoch_note_card[10]] : [],
      local.tenant_has_tab[each.key]["screener_overview"] ? local.tenant_dashboard_screener_overview_layout[each.key] : [],
      # Tab 11 (Heat Pump Journey): CESN-only, placed for the cesn tenant only.
      flatten([for k in [each.key] : local.tenant_dashboard_heat_pump_layout if local.tenant_has_tab[k]["heat_pump_energy_journey"]]),
    )
  }
}
