# Plesk PHP Migrator

An interactive Bash utility for bulk migration of PHP versions across websites hosted on Plesk for Linux.

The script discovers registered PHP handlers and their associated websites, builds a migration plan, and allows administrators to move websites from one PHP version to another while preserving their PHP handler type. All changes require explicit confirmation and are logged for potential rollback.

## Features

- Automatic discovery of registered PHP versions and handlers.
- Website counts grouped by PHP version.
- Interactive and command-line selection of source and target versions.
- Migration preview and dry-run mode.
- Preservation of PHP handler types, including PHP-FPM, dedicated PHP-FPM and FastCGI, where corresponding handlers are available.
- Preservation of explicitly configured Nginx PHP processing settings for FPM handlers.
- Domain exclusions and limited batch migrations.
- Explicit confirmation before changing any websites.
- Per-domain verification of PHP handler assignments.
- Detailed migration logs and rollback support.
- Protection against concurrent executions of the script.

## Requirements

- Plesk for Linux with a working `plesk` CLI and accessible local Plesk database.
- Bash 4 or later and standard Linux command-line utilities, including `flock`.
- Root privileges.
- Both the source and destination PHP handlers must be registered and enabled in Plesk.

The script does not install PHP versions, modify service plans, or write directly to the Plesk database. It queries the Plesk database to discover website settings and uses the Plesk CLI to apply changes.

## Usage

### Download

```bash
curl -fSL https://raw.githubusercontent.com/Razva/newbadmin/refs/heads/master/plesk/plesk-php-migrate/plesk-php-migrate.sh -o plesk-php-migrate.sh && chmod +x plesk-php-migrate.sh
```

### Interactive mode

```bash
./plesk-php-migrate.sh
```

The script displays the detected PHP versions, the number of websites assigned to each version, and the number of enabled handlers. Select the source and destination versions using their `major.minor` numbers, such as `7.4` and `8.3`.

The script then displays the proposed handler mappings and affected domains. Type `APPLY` to confirm, or enter anything else to cancel.

### Migrate a specific PHP version

```bash
./plesk-php-migrate.sh --from 7.4 --to 8.3
```

All eligible hosted websites using PHP 7.4 are considered for migration to PHP 8.3. Confirmation is still required.

### Dry run

```bash
./plesk-php-migrate.sh --from 7.4 --to 8.3 --dry-run
```

Displays the migration plan without modifying any website. Use this to verify the affected domains and handler mappings before a migration.

### Migrate a limited number of websites

```bash
./plesk-php-migrate.sh --from 7.4 --to 8.3 --limit 1
```

The first eligible website in alphabetical order is selected. This is useful for testing compatibility before migrating the remaining websites.

To migrate a larger batch:

```bash
./plesk-php-migrate.sh --from 7.4 --to 8.3 --limit 5
```

### Exclude specific domains

Create a plain-text file containing one exact domain name per line. Blank lines and `#` comments are supported.

Example `exclude.txt`:

```text
# Legacy applications
legacy.example.com
oldshop.example.com
customer.example.org
```

Run the migration with the exclusion file:

```bash
./plesk-php-migrate.sh --from 7.4 --to 8.3 --exclude ./exclude.txt
```

Exclusions can also be combined with `--limit` and `--dry-run`:

```bash
./plesk-php-migrate.sh --from 7.4 --to 8.3 \
  --exclude ./exclude.txt --limit 5 --dry-run
```

## Command-line options

| Option | Description |
| --- | --- |
| `--from VERSION` | Source PHP version in `major.minor` format. |
| `--to VERSION` | Destination PHP version in `major.minor` format. |
| `--dry-run` | Preview a migration or rollback without applying changes. |
| `--limit N` | Select the first N eligible websites alphabetically. `0` means unlimited. |
| `--exclude FILE` | Skip exact domain names listed in the specified file. |
| `--rollback PLAN` | Reverse attempted changes from a previous migration plan. |
| `--help`, `-h` | Display usage information. |

If either version is omitted in migration mode, the script prompts for it. Rollback mode must be used separately from source, target, exclusion and batch-limit options.

## PHP handler mapping

The script preserves the existing PHP handler type rather than forcing every website onto a single handler.

Example mappings:

| Source handler | Destination handler |
| --- | --- |
| `plesk-php74-fpm` | `plesk-php83-fpm` |
| `plesk-php74-fpm-dedicated` | `plesk-php83-fpm-dedicated` |
| `plesk-php74-fastcgi` | `plesk-php83-fastcgi` |
| `plesk-php74-cgi` | `plesk-php83-cgi` |

These IDs are illustrative; the actual handlers are discovered from Plesk.

The script prefers an enabled destination handler with the same Plesk family and suffix. If that is unavailable, it accepts a destination handler only if there is exactly one enabled candidate of the same type and target version.

Websites are skipped if their handler is unrecognized, the source handler is disabled, or no unambiguous enabled destination handler exists. Websites without PHP enabled and domains without physical hosting are not included.

For FPM handlers, explicitly stored `nginxServePhp` settings are passed to Plesk when applying the change. The script does not invent an Nginx setting when no explicit value is stored.

## Migration logs

Each confirmed migration or rollback creates a private, timestamped directory under:

```text
/root/plesk-php-migrations/
```

Each run contains:

| File | Description |
| --- | --- |
| `plan.tsv` | Hostname, affected domains, original and target PHP handlers, and Nginx PHP settings. |
| `attempted.tsv` | Plan rows for which a change was attempted. |
| `results.tsv` | Per-domain migration or rollback results. |
| `commands.log` | Executed Plesk update commands and their output. |

The script prints the log directory and, for migrations, the exact rollback command. Keep the entire run directory, not just `plan.tsv`.

Before each change, the script rechecks the domain's current handler and Nginx setting. If the assignment has changed since the preview, the domain is skipped. It verifies the resulting assignment after a successful CLI command and stops the remaining batch if the update command or post-change verification fails. A failed pre-change database read is logged and the script continues to the next domain.

## Rollback

To preview a rollback, use the `plan.tsv` file from the original migration:

```bash
./plesk-php-migrate.sh --rollback \
  /root/plesk-php-migrations/RUN/plan.tsv --dry-run
```

Replace `RUN` with the actual timestamped directory name.

To perform the rollback:

```bash
./plesk-php-migrate.sh --rollback \
  /root/plesk-php-migrations/RUN/plan.tsv
```

Type `ROLLBACK` when prompted.

Rollback reverses the handler mapping only for websites listed in the original `attempted.tsv`. A website is skipped if its current handler or Nginx setting no longer matches the expected state. The original handler must still be registered and enabled, and the plan must belong to the same hostname.

Rollback restores PHP handler assignments; it is not a full website, database, or PHP configuration backup. Review failed or skipped entries manually.

## Recommended migration workflow

1. Verify that current backups are available and the destination PHP handlers are enabled.
2. Run a dry run to review the migration plan.
3. Migrate one website using `--limit 1`.
4. Check the website, application logs, PHP errors, and critical application functionality.
5. Migrate the remaining websites in manageable batches, excluding applications that require legacy PHP versions.
6. Review the migration logs and verify that the websites are functioning correctly.
7. Retain the original PHP versions and handlers until the migration has been validated and rollback is no longer needed.

## Important notes

- A successful PHP handler change does not guarantee application compatibility with the destination PHP version.
- PHP handler changes may restart or reload web services. Schedule migrations appropriately on production servers.
- The script does not copy PHP extensions, PHP configuration files, or application dependencies between PHP versions. Verify that the destination environment meets each application's requirements.
- Service plans are not changed. Subscription synchronization or subsequent service-plan changes may affect PHP assignments; review these separately where applicable.
- Discovery relies on Plesk's handler-list output and internal database schema. Compatibility with every Plesk release and custom handler configuration is not guaranteed.
- Bash syntax and key migration workflows have been tested using simulated Plesk CLI responses. Live-server behavior has not been validated; start with a dry run and a single-site pilot.

## Plesk CLI reference

- [PHP handlers (`php_handler`)](https://docs.plesk.com/en-US/obsidian/cli-linux/using-command-line-utilities/php_handler-php-handlers.72490/)
- [Plesk for Linux CLI documentation](https://docs.plesk.com/en-US/obsidian/cli-linux/)
