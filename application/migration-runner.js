import { createHash, randomUUID } from "node:crypto";
import { readdir, readFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const migrationFilenamePattern = /^\d{4,}_[a-z0-9]+(?:_[a-z0-9]+)*\.(sql|js)$/;
const mariadbLockName = "catalog_schema_migrations";
const mariadbLockLeaseSeconds = 300;
const mariadbLockAcquireTimeoutMs = 30 * 1000;
const mariadbLockHeartbeatMs = 60 * 1000;
const mongoLockId = "__migration_lock__";
const mongoLockLeaseMs = 5 * 60 * 1000;
const mongoLockAcquireTimeoutMs = 30 * 1000;
const mongoLockHeartbeatMs = 60 * 1000;

const checksum = (contents) =>
  createHash("sha256").update(contents.replace(/\r\n/g, "\n")).digest("hex");

const wait = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds));

const isRetryableMariaDbLockError = (error) =>
  [1205, 1213].includes(Number(error.errno)) ||
  ["ER_LOCK_WAIT_TIMEOUT", "ER_LOCK_DEADLOCK"].includes(error.code);

const readMigrationFiles = async (directory, extension) => {
  const entries = await readdir(directory, { withFileTypes: true });
  const names = entries.filter((entry) => entry.isFile() && entry.name.endsWith(extension)).map((entry) => entry.name);
  names.sort();

  const migrations = [];
  for (const name of names) {
    if (!migrationFilenamePattern.test(name)) {
      throw new Error(`Invalid migration filename: ${name}`);
    }
    const contents = await readFile(join(directory, name), "utf8");
    migrations.push({ name, checksum: checksum(contents), contents });
  }
  return migrations;
};

const mariadbMigrationsDirectory = fileURLToPath(new URL("./migrations/mariadb/", import.meta.url));
const mongoMigrationsDirectory = fileURLToPath(new URL("./migrations/mongodb/", import.meta.url));

export const runMariaDbMigrations = async (connection) => {
  await connection.query(`
    CREATE TABLE IF NOT EXISTS schema_migrations (
      migration_id VARCHAR(191) NOT NULL PRIMARY KEY,
      checksum CHAR(64) NOT NULL,
      applied_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
    ) ENGINE=InnoDB
  `);

  await connection.query(`
    CREATE TABLE IF NOT EXISTS schema_migration_locks (
      lock_name VARCHAR(191) NOT NULL PRIMARY KEY,
      owner CHAR(36) NULL,
      lease_expires_at DATETIME(6) NULL
    ) ENGINE=InnoDB
  `);

  const owner = randomUUID();
  const deadline = Date.now() + mariadbLockAcquireTimeoutMs;
  while (Date.now() < deadline) {
    try {
      await connection.execute(
        "INSERT IGNORE INTO schema_migration_locks (lock_name) VALUES (?)",
        [mariadbLockName],
      );
      const [result] = await connection.execute(
        `UPDATE schema_migration_locks
         SET owner = ?, lease_expires_at = TIMESTAMPADD(SECOND, ?, UTC_TIMESTAMP(6))
         WHERE lock_name = ?
           AND (owner IS NULL OR owner = ? OR lease_expires_at <= UTC_TIMESTAMP(6))`,
        [owner, mariadbLockLeaseSeconds, mariadbLockName, owner],
      );
      if (result.affectedRows === 1) break;
    } catch (error) {
      if (!isRetryableMariaDbLockError(error)) throw error;
    }
    await wait(250);
  }

  const [lockRows] = await connection.execute(
    "SELECT owner FROM schema_migration_locks WHERE lock_name = ?",
    [mariadbLockName],
  );
  if (lockRows[0]?.owner !== owner) {
    throw new Error("Could not acquire the MariaDB migration lock within 30 seconds");
  }

  let heartbeatError;
  let heartbeatInFlight = false;
  const assertMariaDbLockHeld = () => {
    if (heartbeatError) {
      throw new Error("Could not renew the MariaDB migration lock", { cause: heartbeatError });
    }
  };
  const heartbeatTimer = setInterval(async () => {
    if (heartbeatInFlight) return;
    heartbeatInFlight = true;
    try {
      const [result] = await connection.execute(
        `UPDATE schema_migration_locks
         SET lease_expires_at = TIMESTAMPADD(SECOND, ?, UTC_TIMESTAMP(6))
         WHERE lock_name = ? AND owner = ?`,
        [mariadbLockLeaseSeconds, mariadbLockName, owner],
      );
      if (result.affectedRows !== 1) {
        throw new Error("MariaDB migration lock lease was lost");
      }
    } catch (error) {
      heartbeatError = error;
    } finally {
      heartbeatInFlight = false;
    }
  }, mariadbLockHeartbeatMs);
  heartbeatTimer.unref();

  try {
    const [appliedRows] = await connection.query("SELECT migration_id, checksum FROM schema_migrations");
    const applied = new Map(appliedRows.map((row) => [row.migration_id, row.checksum]));
    const migrations = await readMigrationFiles(mariadbMigrationsDirectory, ".sql");
    const availableMigrations = new Set(migrations.map((migration) => migration.name.slice(0, -4)));

    for (const migrationId of applied.keys()) {
      if (!availableMigrations.has(migrationId)) {
        throw new Error(`Applied MariaDB migration file is missing: ${migrationId}`);
      }
    }

    for (const migration of migrations) {
      assertMariaDbLockHeld();
      const migrationId = migration.name.slice(0, -4);
      const appliedChecksum = applied.get(migrationId);
      if (appliedChecksum) {
        if (appliedChecksum !== migration.checksum) {
          throw new Error(`Applied MariaDB migration was modified: ${migration.name}`);
        }
        console.log(`MariaDB migration already applied: ${migrationId}`);
        continue;
      }

      console.log(`Applying MariaDB migration: ${migrationId}`);
      await connection.query(migration.contents);
      assertMariaDbLockHeld();
      await connection.execute(
        "INSERT INTO schema_migrations (migration_id, checksum) VALUES (?, ?)",
        [migrationId, migration.checksum],
      );
    }
  } finally {
    clearInterval(heartbeatTimer);
    await connection.execute(
      `UPDATE schema_migration_locks SET owner = NULL, lease_expires_at = NULL
       WHERE lock_name = ? AND owner = ?`,
      [mariadbLockName, owner],
    );
  }
};

const acquireMongoMigrationLock = async (history) => {
  const owner = randomUUID();
  const deadline = Date.now() + mongoLockAcquireTimeoutMs;

  while (Date.now() < deadline) {
    const now = new Date();
    try {
      const result = await history.updateOne(
        {
          _id: mongoLockId,
          $or: [{ owner }, { leaseExpiresAt: { $lte: now } }],
        },
        { $set: { owner, leaseExpiresAt: new Date(now.getTime() + mongoLockLeaseMs) } },
        { upsert: true },
      );
      if (result.matchedCount === 1 || result.upsertedCount === 1) return owner;
    } catch (error) {
      if (error.code !== 11000) throw error;
    }
    await wait(250);
  }

  throw new Error("Could not acquire the MongoDB migration lock within 30 seconds");
};

const startMongoMigrationLockHeartbeat = (history, owner) => {
  let heartbeatError;
  let heartbeatInFlight = false;
  const timer = setInterval(async () => {
    if (heartbeatInFlight) return;
    heartbeatInFlight = true;
    try {
      const result = await history.updateOne(
        { _id: mongoLockId, owner },
        { $set: { leaseExpiresAt: new Date(Date.now() + mongoLockLeaseMs) } },
      );
      if (result.matchedCount !== 1) {
        throw new Error("MongoDB migration lock lease was lost");
      }
    } catch (error) {
      heartbeatError = error;
    } finally {
      heartbeatInFlight = false;
    }
  }, mongoLockHeartbeatMs);
  timer.unref();

  return {
    assertHeld() {
      if (heartbeatError) {
        throw new Error("Could not renew the MongoDB migration lock", { cause: heartbeatError });
      }
    },
    stop() {
      clearInterval(timer);
    },
  };
};

export const runMongoDbMigrations = async (database) => {
  const history = database.collection("schema_migrations");
  const owner = await acquireMongoMigrationLock(history);
  const heartbeat = startMongoMigrationLockHeartbeat(history, owner);

  try {
    const migrations = await readMigrationFiles(mongoMigrationsDirectory, ".js");
    const appliedRows = await history.find({ _id: { $ne: mongoLockId } }).toArray();
    const applied = new Map(appliedRows.map((row) => [row._id, row.checksum]));
    const availableMigrations = new Set(migrations.map((migration) => migration.name.slice(0, -3)));

    for (const migrationId of applied.keys()) {
      if (!availableMigrations.has(migrationId)) {
        throw new Error(`Applied MongoDB migration file is missing: ${migrationId}`);
      }
    }

    for (const migration of migrations) {
      const migrationId = migration.name.slice(0, -3);
      const appliedChecksum = applied.get(migrationId);
      if (appliedChecksum) {
        if (appliedChecksum !== migration.checksum) {
          throw new Error(`Applied MongoDB migration was modified: ${migration.name}`);
        }
        console.log(`MongoDB migration already applied: ${migrationId}`);
        continue;
      }

      const module = await import(pathToFileURL(join(mongoMigrationsDirectory, migration.name)).href);
      if (typeof module.up !== "function") {
        throw new Error(`MongoDB migration must export an up(database) function: ${migration.name}`);
      }
      console.log(`Applying MongoDB migration: ${migrationId}`);
      await module.up(database);
      heartbeat.assertHeld();
      await history.insertOne({
        _id: migrationId,
        checksum: migration.checksum,
        appliedAt: new Date(),
      });
      applied.set(migrationId, migration.checksum);
    }
  } finally {
    heartbeat.stop();
    await history.deleteOne({ _id: mongoLockId, owner });
  }
};
