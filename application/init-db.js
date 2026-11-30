import { readFile } from "node:fs/promises";
import mysql from "mysql2/promise";
import { createMongoClient } from "./db-clients.js";
import { runMariaDbMigrations, runMongoDbMigrations } from "./migration-runner.js";

const required = (name) => {
  const value = process.env[name];
  if (!value) {
    throw new Error(`Missing required environment variable: ${name}`);
  }
  return value;
};

const connectToMariaDb = async () => {
  for (let attempt = 1; attempt <= 30; attempt += 1) {
    try {
      return await mysql.createConnection({
        host: required("DB_HOST"),
        port: Number(process.env.DB_PORT || 3306),
        database: required("DB_NAME"),
        user: required("DB_USER"),
        password: required("DB_PASSWORD"),
        multipleStatements: true,
      });
    } catch (error) {
      if (!["ECONNREFUSED", "ETIMEDOUT", "EHOSTUNREACH"].includes(error.code) || attempt === 30) {
        throw error;
      }
      console.log(`MariaDB is not ready; retrying (${attempt}/30)`);
      await new Promise((resolve) => setTimeout(resolve, 2000));
    }
  }
  throw new Error("MariaDB connection retry limit reached");
};

const connection = await connectToMariaDb();
const mongo = createMongoClient();

try {
  await runMariaDbMigrations(connection);
  const catalogSeed = await readFile(new URL("./database/catalog-seed.sql", import.meta.url), "utf8");
  await connection.query(catalogSeed);
  console.log("Product catalog seed data initialized");
} finally {
  await connection.end();
}

try {
  await mongo.connect();
  const database = mongo.db(required("MONGO_DB"));
  await runMongoDbMigrations(database);
  const reviews = database.collection("product_reviews");
  await reviews.updateOne(
    { sampleId: "sample-st-001" },
    {
      $setOnInsert: {
        sampleId: "sample-st-001",
        sku: "ST-001",
        reviewer: "Alex",
        rating: 5,
        comment: "Sturdy and convenient for grocery shopping.",
        createdAt: new Date("2025-01-15T12:00:00.000Z"),
      },
    },
    { upsert: true },
  );
  await reviews.updateOne(
    { sampleId: "sample-st-003" },
    {
      $setOnInsert: {
        sampleId: "sample-st-003",
        sku: "ST-003",
        reviewer: "Sam",
        rating: 4,
        comment: "A comfortable everyday mug.",
        createdAt: new Date("2025-01-16T12:00:00.000Z"),
      },
    },
    { upsert: true },
  );
  console.log("Product reviews initialized in MongoDB");
} finally {
  await mongo.close();
}
