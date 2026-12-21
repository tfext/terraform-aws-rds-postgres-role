# terraform-aws-rds-postgres-role

Declares one PostgreSQL role on an RDS instance created by
[`terraform-aws-rds`](https://github.com/tfext/terraform-aws-rds): the tables it
reads and the tables it writes, or, for the one role that owns the schema, the
right to create tables and the extensions it needs. The role signs in with IAM
by default, and the module creates the `rds-db:connect` policy for it.

The work is done by a bundled script (`role.py`) run from `local-exec`
provisioners. It connects as the root user, reading the root password from the
RDS-managed secret (`master_user_secret_arn`) with the AWS CLI at run time, so
the password never enters the Terraform state.

```hcl
module "schema_role" {
  source       = "github.com/tfext/terraform-aws-rds-postgres-role?ref=<tag>"
  name         = "app-schema"
  schema_owner = true
  extensions   = ["postgis", "pg_trgm"]
  database     = local.database
}

module "app_role" {
  source   = "github.com/tfext/terraform-aws-rds-postgres-role?ref=<tag>"
  name     = "app"
  read     = ["counties"]
  write    = ["properties", "property_notes"]
  owned_by = module.schema_role.name
  database = local.database
}

module "reporting_role" {
  source   = "github.com/tfext/terraform-aws-rds-postgres-role?ref=<tag>"
  name     = "reporting"
  read     = ["*"]
  owned_by = module.schema_role.name
  database = local.database
}

locals {
  database = {
    identifier        = "app-db"
    host              = module.db.host
    port              = module.db.port
    name              = module.db.name
    resource_id       = module.db.resource_id
    master_secret_arn = module.db.master_user_secret_arn
  }
}
```

Requirements
------------

Where Terraform runs needs `python3`, `psql` (the database's major version or
newer) and the AWS CLI. The CLI can't use the provider's credentials, so give
it the same ones with `aws`: the provider's profile and the role it assumes.
Left unset, it uses the environment's credentials, such as `AWS_PROFILE`. They
need to read the master secret, to sign in to the database as `owned_by`
(`rds-db:connect`) and, with a `tunnel`, to describe the autoscaling group and
start SSM sessions on its instances.

A `tunnel` also needs the Session Manager plugin (`session-manager-plugin`) on
the `PATH`.

| Tool                     | Install                                                                                                                                                                                                                  |
|--------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| AWS CLI v2               | [Installing the AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)                                                                                                                 |
| `psql`                   | Debian/Ubuntu: `apt install postgresql-client-<major>` (from the [PostgreSQL apt repository](https://www.postgresql.org/download/linux/ubuntu/)); macOS: `brew install libpq`                                         |
| `session-manager-plugin` | Debian/Ubuntu: `curl -sSo /tmp/smp.deb https://s3.amazonaws.com/session-manager-downloads/plugin/latest/ubuntu_64bit/session-manager-plugin.deb && sudo dpkg -i /tmp/smp.deb`; macOS: `brew install --cask session-manager-plugin`; others: [Installing the plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html) |

The script checks for these before changing anything, and stops with an error
naming whichever are missing.

The database must have been created with `manage_master_password = true`.

Inputs
------

| Name           | Type           | Default | Description                                                                                                                          |
|----------------|----------------|---------|--------------------------------------------------------------------------------------------------------------------------------------|
| `name`         | `string`       | -       | The role's name. Lowercase letters, digits, `_` and `-`, starting with a letter, up to 63 characters                                 |
| `database`     | `object`       | -       | `{ identifier, host, port, name, resource_id, master_secret_arn }`: the instance's identifier and its outputs from `terraform-aws-rds` |
| `tunnel`       | `object`       | `null`  | `{ autoscaling_group }`: reach a private database through an SSM port-forwarding session on an in-service instance of this group     |
| `aws`          | `object`       | `{}`    | `{ profile, role_arn }`, both optional: the credentials for the script's AWS CLI calls, a profile and then a role assumed from it   |
| `read`         | `list(string)` | `[]`    | Tables the role reads. `["*"]` means every table, now and later                                                                       |
| `write`        | `list(string)` | `[]`    | Tables the role reads and writes, with the sequences they own. `["*"]` means every table and sequence, now and later                  |
| `truncate`     | `bool`         | `false` | Also grant `TRUNCATE` on the tables in `write`, so emptying them is one statement. Only allowed with `write`                         |
| `track_tables` | `bool`         | `false` | Re-run the grants when a named table in `read` or `write` is dropped and recreated, or created. Every plan reads the tables from the database (see below) |
| `schema_owner` | `bool`         | `false` | Make this the role that owns the schema: `CREATE` on schema `public`, and no table grants                                            |
| `create_schemas` | `bool`       | `false` | Also grant the `schema_owner` role `CREATE` on the database, so its migrations can create schemas. Only allowed with `schema_owner` |
| `owned_by`     | `string`       | `null`  | The schema role that owns the tables in `read` and `write`. The grants are made signed in as it, with IAM. Required when either is set |
| `extensions`   | `list(string)` | `[]`    | Extensions created by the root user before anything else. Only allowed with `schema_owner`                                           |
| `schema`       | `string`       | `"public"` | The schema whose tables `read` and `write` name, and that `"*"` means. For a schema other than `public`, the role also gets `USAGE` on it, granted by `owned_by` |
| `password_secret_arn` | `string` | `null` | A Secrets Manager secret for the role's password, as JSON `{"username", "password"}`, for a client that can't sign in with IAM. The script reads it at run time, or generates a password and stores it when the secret has no value yet, and sets the role's password, so it never enters the state. Only with `iam = false` |
| `iam`          | `bool`         | `true`  | Sign in with IAM: the role gets `rds_iam`, and the module creates the connect policy                                                 |

Outputs
-------

| Name                 | Description                                                                                                   |
|----------------------|---------------------------------------------------------------------------------------------------------------|
| `name`               | The role's name, available once the role and its grants exist                                                |
| `connect_policy_arn` | IAM policy allowing `rds-db:connect` as this role, to attach to whatever signs in as it. `null` when `iam` is `false` |

What it does
------------

On create:

1. Creates any `extensions` (`CREATE EXTENSION IF NOT EXISTS`).
2. Creates the role as a login role if it doesn't exist, and grants it
   `rds_iam` when `iam` is on (revokes it when off).
3. For the schema owner: `GRANT CREATE, USAGE ON SCHEMA public`. Root is never
   made a member of it: RDS makes any member of `rds_iam`, however indirect,
   sign in with IAM only, which would stop root's password working. Anyone
   managing the schema owner's tables signs in as it, with IAM.
4. For any other role: `CONNECT, TEMP` on the database and `USAGE` on schema
   `public`. Then, signed in as `owned_by` with an IAM token, it revokes all
   the role's privileges on `owned_by`'s tables and sequences, and its
   default privileges from `owned_by`, and grants its lists:

   | List                  | Grants                                                                                              |
   |-----------------------|-----------------------------------------------------------------------------------------------------|
   | named table in `read`  | `SELECT`                                                                                            |
   | named table in `write` | `SELECT, INSERT, UPDATE, DELETE` (and `TRUNCATE` with `truncate`), and `USAGE, SELECT` on the sequences the table owns |
   | `read = ["*"]`         | `SELECT` on all tables, and the same as a default privilege for new tables of `owned_by`            |
   | `write = ["*"]`        | The write grants on all tables and sequences, and the same as default privileges for `owned_by`     |

   A named table, or an `owned_by` role, that doesn't exist stops the apply
   with an error, before anything is changed.

5. With `password_secret_arn`, reads the role's password from the secret, or,
   when the secret has no value yet, generates one and stores it there as
   `{"username", "password"}`, and sets it as root with `ALTER ROLE ...
   PASSWORD`, sending only its SCRAM-SHA-256 verifier, so the password is never
   in a statement the server could log. Neither appears in the `DEBUG` trace.
   The secret's value is read on every run of these steps, so a password
   changed in the secret is set by replacing `terraform_data.grants`
   (`terraform apply -replace=...`). A secret whose `username` isn't the
   role's is rewritten with the same password. The secret is read in its own
   ARN's region. With `iam = false` and no `password_secret_arn` (removed, or
   never set), the role's password is cleared (`PASSWORD NULL`).

With `schema` set to another schema than `public`, the grants in step 4 are on
that schema's tables, and `owned_by` grants `USAGE` on it too. The schema must
exist and `owned_by` must own it or hold `USAGE` on it with the grant option,
or the apply stops before changing anything. Changing `schema` to another
schema replaces the role (dropped and created again), so it keeps nothing in
the schema it left. The role keeps `USAGE` on `public` from root, with no table grants
there. A reporting role reading only a schema of views:

```hcl
resource "aws_secretsmanager_secret" "reporting" {
  name = "app/reporting-db"
}

module "reporting_role" {
  source              = "github.com/tfext/terraform-aws-rds-postgres-role?ref=<tag>"
  name                = "reporting"
  schema              = "reporting"
  read                = ["*"]
  iam                 = false
  password_secret_arn = aws_secretsmanager_secret.reporting.arn
  owned_by            = module.schema_role.name
  database            = local.database
}
```

The credentials in `aws` then also need `secretsmanager:GetSecretValue` and
`secretsmanager:PutSecretValue` on the secret.

Root's statements run in one transaction, and the owner's in another. Every
step is idempotent, so a run that fails between them is completed by the next.

Changing the role's grants or extensions re-runs these steps without dropping
the role. Changing `tunnel` or `aws` doesn't re-run them. Only a change of
`name` or database replaces it.

Grants belong to tables, so dropping and recreating a table drops the role's
grants on it, while nothing in Terraform changes. With `track_tables`, every
plan runs the script read-only (through the `tunnel`, if there is one) to hash
the oids of the role's named tables, and a change of the hash re-runs the
grants. A recreated table gets a new oid, so rebuilding the schema shows up in
the next plan as the grants being replaced. Only the role's own named tables
count: other tables, and the grants themselves, don't change the hash. A named
table that doesn't exist yet is left out, so creating it re-runs the grants
too. The plan needs the database reachable, and the external provider
(`hashicorp/external`). `"*"` lists need no tracking: their default privileges
cover new tables.

On destroy, the role's privileges on `owned_by`'s tables (including default
privileges) are revoked as `owned_by`, then root revokes the rest and drops the
role. A schema owner that still owns tables can't be
dropped: PostgreSQL refuses, the error says why, and nothing is changed.

Private databases
-----------------

With a `tunnel`, each run of the script (create and destroy alike) finds an
in-service instance of the group, starts an
`AWS-StartPortForwardingSessionToRemoteHost` session from a free local port to
`database.host`, and ends it when the script finishes. psql connects to the
local port with `PGHOSTADDR`, keeping `PGHOST` as the database's hostname, so
TLS is checked against the real name. The instance is looked up on every run,
so a destroy still works after the group's instances have been replaced.

The instances need the SSM agent and `AmazonSSMManagedInstanceCore`, and the
database's security group must allow them, as for the hosts of an
`aws-ecs-cluster`:

```hcl
module "schema_role" {
  source       = "github.com/tfext/terraform-aws-rds-postgres-role?ref=<tag>"
  name         = "app-schema"
  schema_owner = true
  database     = local.database
  tunnel       = { autoscaling_group = "app_ecs_hosts" }
  aws          = { profile = "ops", role_arn = "arn:aws:iam::123456789012:role/terraform" }
}
```

The database's `host` isn't known until it exists, so a new database and its
roles take two applies: `-target` the database first.

Set `DEBUG=1` in the environment to see the commands and SQL the script runs.
