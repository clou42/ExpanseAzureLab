# Tycho Docking Dispatch: App Service -> queue -> Function -> lab VMs.
# The worker has no subscription-wide role and can run diagnostics only on
# Rocinante and Scopuli. The vulnerable request/worker handoff is in app code.

resource "azurerm_storage_account" "docking_bus" {
  name                            = "tychodock${random_string.storage_suffix.result}"
  resource_group_name             = azurerm_resource_group.res-114.name
  location                        = azurerm_resource_group.res-114.location
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  account_kind                    = "StorageV2"
  min_tls_version                 = "TLS1_2"
  allow_nested_items_to_be_public = false
}

resource "azurerm_storage_queue" "docking_requests" {
  name               = "tycho-docking-requests"
  storage_account_id = azurerm_storage_account.docking_bus.id
}

resource "azurerm_storage_queue" "docking_results" {
  name               = "tycho-docking-results"
  storage_account_id = azurerm_storage_account.docking_bus.id
}

# The web app can submit jobs and drain results; only this dedicated account
# is in scope. The Function uses its own host-storage connection for bindings.
resource "azurerm_role_assignment" "tycho_docking_queue" {
  scope                = azurerm_storage_account.docking_bus.id
  role_definition_name = "Storage Queue Data Contributor"
  principal_id         = azurerm_linux_web_app.tycho-terminal.identity[0].principal_id
}

resource "azurerm_linux_function_app" "docking_worker" {
  name                        = "tycho-docking-worker-${random_string.webapp_suffix.result}"
  resource_group_name         = azurerm_resource_group.res-114.name
  location                    = azurerm_resource_group.res-114.location
  service_plan_id             = azurerm_service_plan.app_tycho_terminal_serviceplan.id
  storage_account_name        = azurerm_storage_account.docking_bus.name
  storage_account_access_key  = azurerm_storage_account.docking_bus.primary_access_key
  functions_extension_version = "~4"
  https_only                  = true
  zip_deploy_file             = "${path.module}/docking_worker/docking-worker.zip"

  identity { type = "SystemAssigned" }

  site_config {
    always_on = true
    application_stack { node_version = "22" }

    # The queue trigger polls Storage outbound; no public HTTP ingress is needed.
    ip_restriction_default_action     = "Deny"
    scm_ip_restriction_default_action = "Deny"

    dynamic "ip_restriction" {
      for_each = local.client_ip_rules
      content {
        ip_address = "${ip_restriction.key}/32"
        action     = "Allow"
        name       = ip_restriction.value == 0 ? "AllowClientIP" : "AllowClientIP-${replace(ip_restriction.key, ".", "-")}"
        priority   = 100 + ip_restriction.value
      }
    }

    dynamic "scm_ip_restriction" {
      for_each = local.client_ip_rules
      content {
        ip_address = "${scm_ip_restriction.key}/32"
        action     = "Allow"
        name       = scm_ip_restriction.value == 0 ? "AllowClientIP" : "AllowClientIP-${replace(scm_ip_restriction.key, ".", "-")}"
        priority   = 100 + scm_ip_restriction.value
      }
    }
  }

  app_settings = {
    FUNCTIONS_WORKER_RUNTIME = "node"
    WEBSITE_RUN_FROM_PACKAGE = "1"
    PACKAGE_HASH             = filesha256("${path.module}/docking_worker/docking-worker.zip")
    ARM_SUBSCRIPTION_ID      = data.azurerm_client_config.current.subscription_id
    ARM_RESOURCE_GROUP       = azurerm_resource_group.res-114.name
  }

  depends_on = [
    azurerm_storage_queue.docking_requests,
    azurerm_storage_queue.docking_results,
  ]
}

resource "azurerm_role_definition" "docking_worker_vm_diagnostic" {
  name        = "TychoDockingRunCommand_${var.config.lab_uniq_id}"
  scope       = azurerm_resource_group.res-114.id
  description = "Run diagnostics on the two Tycho docking lab VMs."
  permissions {
    actions = [
      "Microsoft.Compute/virtualMachines/read",
      "Microsoft.Compute/virtualMachines/runCommand/action",
    ]
    not_actions = []
  }
  assignable_scopes = [azurerm_resource_group.res-114.id]
}

resource "azurerm_role_assignment" "docking_worker_rocinante" {
  scope              = azurerm_linux_virtual_machine.rocinante.id
  role_definition_id = azurerm_role_definition.docking_worker_vm_diagnostic.role_definition_resource_id
  principal_id       = azurerm_linux_function_app.docking_worker.identity[0].principal_id
}

resource "azurerm_role_assignment" "docking_worker_scopuli" {
  scope              = azurerm_linux_virtual_machine.scopuli.id
  role_definition_id = azurerm_role_definition.docking_worker_vm_diagnostic.role_definition_resource_id
  principal_id       = azurerm_linux_function_app.docking_worker.identity[0].principal_id
}

output "docking_worker_name" {
  description = "Queue-triggered Function that executes Tycho docking diagnostics."
  value       = var.config.verbose ? azurerm_linux_function_app.docking_worker.name : null
}

output "docking_queue_account_name" {
  description = "Dedicated account holding the docking request and result queues."
  value       = var.config.verbose ? azurerm_storage_account.docking_bus.name : null
}

# Existing deployments need an additive schema change; rerunning the original
# Scopuli seed would fail on its already-created tables and users.
locals {
  docking_schema_sql = <<-SQL
    IF OBJECT_ID(N'dbo.docking_jobs', N'U') IS NULL
      CREATE TABLE dbo.docking_jobs (
        id NVARCHAR(36) NOT NULL PRIMARY KEY,
        ship NVARCHAR(80) NOT NULL,
        target_vm NVARCHAR(80) NOT NULL,
        probe_target NVARCHAR(160) NOT NULL,
        status NVARCHAR(20) NOT NULL,
        created_at NVARCHAR(40) NOT NULL,
        completed_at NVARCHAR(40) NULL,
        result NVARCHAR(MAX) NULL
      );
    GO
    GRANT SELECT, INSERT, UPDATE ON OBJECT::dbo.docking_jobs TO [${azurerm_linux_web_app.tycho-terminal.name}];
  SQL
}

resource "azurerm_virtual_machine_run_command" "scopuli_docking_schema" {
  name               = "scopuli_docking_schema"
  location           = azurerm_resource_group.res-114.location
  virtual_machine_id = azurerm_linux_virtual_machine.scopuli.id
  source {
    script = <<-EOT
      set -euo pipefail
      echo "${base64encode(local.docking_schema_sql)}" | base64 -d > /tmp/docking_schema.sql
      curl -sS -H "Metadata:true" "http://169.254.169.254/metadata/identity/oauth2/token?resource=https://database.windows.net/&api-version=2018-02-01" \
        | jq -r .access_token > /tmp/access.tkn
      sqlcmd -S tcp:${azurerm_mssql_server.tycho.fully_qualified_domain_name} \
             -d ${azurerm_mssql_database.tycho-db.name} \
             --authentication-method ActiveDirectoryManagedIdentity \
             -I -i /tmp/docking_schema.sql -P /tmp/access.tkn
      rm -f /tmp/docking_schema.sql /tmp/access.tkn
    EOT
  }
  depends_on = [
    azurerm_virtual_machine_run_command.scopuli_trigger_escalation_grants,
    azurerm_linux_web_app.tycho-terminal,
  ]
}
