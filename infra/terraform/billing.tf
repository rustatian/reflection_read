resource "google_billing_budget" "monthly" {
  billing_account = var.billing_account_id
  display_name    = "Reflection Read Monthly Budget"

  budget_filter {
    projects               = ["projects/${data.google_project.current.number}"]
    calendar_period        = "MONTH"
    credit_types_treatment = "EXCLUDE_ALL_CREDITS"
  }

  amount {
    specified_amount {
      currency_code = var.budget_currency_code
      units         = tostring(var.budget_amount_units)
    }
  }

  dynamic "threshold_rules" {
    for_each = var.budget_threshold_percents

    content {
      threshold_percent = threshold_rules.value
      spend_basis       = "CURRENT_SPEND"
    }
  }

  depends_on = [
    google_project_service.apis["billingbudgets.googleapis.com"],
    google_project_service.apis["cloudbilling.googleapis.com"],
  ]
}
