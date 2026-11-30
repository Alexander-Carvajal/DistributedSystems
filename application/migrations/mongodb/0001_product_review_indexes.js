export async function up(database) {
  const reviews = database.collection("product_reviews");
  await reviews.createIndex(
    { sku: 1, createdAt: -1 },
    { name: "sku_1_createdAt_-1" },
  );
  await reviews.createIndex(
    { idempotencyKey: 1 },
    { name: "idempotencyKey_1", unique: true, sparse: true },
  );
  await reviews.createIndex(
    { sampleId: 1 },
    { name: "sampleId_1", unique: true, sparse: true },
  );
}
