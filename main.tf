data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

locals {
  # What the role is. A change here re-runs the grants. schema, create_schemas and password_secret_arn are added
  # only when set, so a role that leaves them at their defaults keeps its trigger
  role = merge(
    {
      name         = var.name
      region       = data.aws_region.current.region
      database     = var.database
      read         = var.read
      write        = var.write
      truncate     = var.truncate
      schema_owner = var.schema_owner
      owned_by     = var.owned_by
      extensions   = var.extensions
      iam          = var.iam
    },
    var.schema == "public" ? {} : { schema = var.schema },
    var.create_schemas ? { create_schemas = true } : {},
    # The secret, not its value: rotating the password means replacing terraform_data.grants
    var.password_secret_arn == null ? {} : { password_secret_arn = var.password_secret_arn },
  )
  # How the script reaches the database. Not a trigger, so running from
  # elsewhere (another profile, or CI) doesn't re-run the grants
  config      = merge(local.role, { tunnel = var.tunnel, aws = var.aws })
  script_path = "${path.module}/role.py"
}

# The role itself. Replaced only when the role's identity changes, so a change
# to its grants or extensions never drops it. Destroying it revokes the role's
# privileges and drops it, using the script and configuration saved by the
# last apply.
resource "terraform_data" "role" {
  # A role moved to another schema is dropped and created again, so it keeps no privileges in the
  # schema it left. schema is a key only when set, so a role in public keeps its trigger
  triggers_replace = merge(
    {
      name     = var.name
      database = var.database.identifier
      db_name  = var.database.name
    },
    var.schema == "public" ? {} : { schema = var.schema },
  )

  input = {
    script = file(local.script_path)
    config = jsonencode(local.config)
  }

  provisioner "local-exec" {
    when        = destroy
    command     = "printf '%s' \"$INPUT\" | python3 -c \"$SCRIPT_CONTENT\" destroy"
    environment = { SCRIPT_CONTENT = self.output.script, INPUT = self.output.config }
  }
}

# With track_tables, a hash of the role's named tables' oids, read on every plan.
# Dropping and recreating one of those tables drops its grants and changes its
# oid, so the hash changes and the grants re-run
data "external" "tables" {
  count   = var.track_tables ? 1 : 0
  program = ["python3", local.script_path, "fingerprint"]
  query   = { config = jsonencode(local.config) }
}

# Creates the role if needed and applies its extensions and grants. Re-runs
# whenever the role's definition changes, or with track_tables, its tables;
# every step is idempotent.
resource "terraform_data" "grants" {
  triggers_replace = merge(
    { role = jsonencode(local.role) },
    { for tables in data.external.tables : "tables" => tables.result.tables },
  )

  provisioner "local-exec" {
    command     = "printf '%s' \"$INPUT\" | python3 '${local.script_path}' create"
    environment = { INPUT = jsonencode(local.config) }
  }

  depends_on = [terraform_data.role]
}

resource "aws_iam_policy" "connect" {
  count = var.iam ? 1 : 0
  name  = "rds-connect-${var.database.identifier}-${var.name}"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "rds-db:connect"
      Resource = "arn:aws:rds-db:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:dbuser:${var.database.resource_id}/${var.name}"
    }]
  })
}
