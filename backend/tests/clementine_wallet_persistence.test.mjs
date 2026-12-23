import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

import { createWalletStore } from "../lib/clementine/wallet.js";
import {
  createMemoryWalletPersistence,
  createPostgresWalletPersistence,
  createAdapterWalletPersistence,
} from "../lib/clementine/wallet_persistence.js";
import { createJsonPersistence } from "../lib/persistence_json.js";
import { createPageReservationStore } from "../lib/clementine/page_cancel.js";
import { createPageLaneTalkAdapter } from "../lib/clementine/page_lane_adapter.js";
import { mountTalkWalletRoute } from "../lib/talk_pipeline.js";
import { runTalkGenerate } from "../lib/talk_generate.js";

function makeFakePgClient() {
  /** @type {Map<string, object>} */
  const balances = new Map();
  /** @type {Map<string, object>} */
  const iap = new Map();
  return {
    balances,
    iap,
    async query(sql, params = []) {
      const q = sql.replace(/\s+/g, " ").trim();
      if (q.startsWith("SELECT owner_id, companion_milliturns") && q.includes("WHERE owner_id")) {
        const row = balances.get(params[0]);
        return { rows: row ? [row] : [] };
      }
      if (q.startsWith("SELECT owner_id, companion_milliturns") && q.includes("FROM wallet_balances")) {
        return { rows: [...balances.values()] };
      }
      if (q.startsWith("SELECT transaction_id, owner_id") && q.includes("WHERE transaction_id")) {
        const row = iap.get(params[0]);
        return { rows: row ? [row] : [] };
      }
      if (q.startsWith("SELECT transaction_id, owner_id") && q.includes("FROM iap_transactions")) {
        return { rows: [...iap.values()] };
      }
      const packCredit = q.startsWith("WITH claimed AS");
      if (packCredit || q.startsWith("INSERT INTO iap_transactions")) {
        if (packCredit) {
          assert.match(q, /ON CONFLICT \(transaction_id\) DO NOTHING RETURNING owner_id/);
          assert.match(q, /INSERT INTO wallet_balances .* FROM claimed ON CONFLICT/);
        }
        const tid = params[0];
        if (iap.has(tid)) {
          return { rowCount: 0, rows: [] };
        }
        const row = {
          transaction_id: tid,
          owner_id: params[1],
          pack_id: params[2],
          companion_turns_credited: params[3],
          page_turns_credited: params[4],
          credited_at: params[5],
          raw_meta: JSON.parse(params[6] || "{}"),
        };
        iap.set(tid, row);
        if (!packCredit) return { rowCount: 1, rows: [row] };
        params = [params[1], params[7], params[8], params[7], params[8]];
      }
      if (packCredit || q.startsWith("INSERT INTO wallet_balances")) {
        const [id, companion, page, grantedCompanion, grantedPage] = params;
        const base = q.includes("wallet_balances.companion_milliturns +")
          ? balances.get(id) : null;
        const next = {
          owner_id: id,
          companion_milliturns: (base?.companion_milliturns ?? 0) + companion,
          page_milliturns: (base?.page_milliturns ?? 0) + page,
          granted_companion_milliturns: (base?.granted_companion_milliturns ?? 0) + grantedCompanion,
          granted_page_milliturns: (base?.granted_page_milliturns ?? 0) + grantedPage,
        };
        balances.set(id, next);
        return { rowCount: 1, rows: [next] };
      }
      if (q === "DELETE FROM iap_transactions") {
        iap.clear();
        return { rowCount: 1, rows: [] };
      }
      if (q === "DELETE FROM wallet_balances") {
        balances.clear();
        return { rowCount: 1, rows: [] };
      }
      throw new Error(`unexpected query in fake pg: ${q}`);
    },
  };
}

test("[wallet-persist] memory backend creditPack is idempotent", async () => {
  const persistence = createMemoryWalletPersistence();
  const wallet = createWalletStore({ persistence });
  const first = await wallet.creditPack({
    ownerId: "alice",
    companionTurns: 10,
    pageTurns: 2,
    transactionId: "txn-m-1",
    meta: { packId: "starter_evening" },
  });
  assert.equal(first.alreadyCredited, false);
  assert.equal(first.companionTurnsLeft, 10);
  const persisted = await persistence.getBalance("alice");
  assert.equal(persisted.companionMilliturns, 10000);
  assert.equal(persisted.pageMilliturns, 2000);
  const second = await wallet.creditPack({
    ownerId: "alice",
    companionTurns: 99,
    pageTurns: 0,
    transactionId: "txn-m-1",
  });
  assert.deepEqual(second, { ...first, alreadyCredited: true });
  assert.deepEqual(await persistence.getBalance("alice"), persisted);
  const ledger = await persistence.getIapTransaction("txn-m-1");
  assert.equal(ledger.packId, "starter_evening");
});

test("[wallet-persist] postgres fake client fail-closed double credit + hydrate", async () => {
  const client = makeFakePgClient();
  const persistence = createPostgresWalletPersistence({ client });
  const wallet = createWalletStore({ persistence });
  const first = await wallet.creditPack({
    ownerId: "bob",
    companionTurns: 140,
    pageTurns: 25,
    transactionId: "txn-pg-1",
    meta: { packId: "starter_evening", productId: "io.them.clementine.pack.starter_evening" },
  });
  assert.equal(first.alreadyCredited, false);
  assert.equal(first.companionTurnsLeft, 140);
  assert.equal(first.pageTurnsLeft, 25);
  assert.equal(client.iap.has("txn-pg-1"), true);

  const dup = await wallet.creditPack({
    ownerId: "bob",
    companionTurns: 140,
    pageTurns: 25,
    transactionId: "txn-pg-1",
  });
  assert.equal(dup.alreadyCredited, true);
  assert.equal(dup.companionTurnsLeft, 140);

  // New process-memory store hydrates from durable tables.
  const wallet2 = createWalletStore({
    persistence: createPostgresWalletPersistence({ client }),
  });
  const hydrated = await wallet2.hydrate();
  assert.equal(hydrated.balances, 1);
  assert.equal(hydrated.transactions, 1);
  assert.equal(wallet2.getBalance("bob").companionTurnsLeft, 140);
  assert.equal(wallet2.hasCreditedTransaction("txn-pg-1"), true);
  const again = await wallet2.creditPack({
    ownerId: "bob",
    companionTurns: 140,
    pageTurns: 25,
    transactionId: "txn-pg-1",
  });
  assert.equal(again.alreadyCredited, true);
  assert.equal(again.companionTurnsLeft, 140);
});

test("[wallet-persist] json adapter domains survive re-hydrate", async (t) => {
  const adapter = jsonFixture(t)();
  const persistence = createAdapterWalletPersistence({ persistence: adapter });
  const wallet = createWalletStore({ persistence });
  await wallet.creditPack({
    ownerId: "cara",
    companionTurns: 5,
    pageTurns: 1,
    transactionId: "txn-json-1",
    meta: { packId: "page_boost" },
  });
  await wallet.flush();

  const wallet2 = createWalletStore({
    persistence: createAdapterWalletPersistence({ persistence: adapter }),
  });
  await wallet2.hydrate();
  assert.equal(wallet2.getBalance("cara").companionTurnsLeft, 5);
  assert.equal(wallet2.getBalance("cara").pageTurnsLeft, 1);
  const dup = await wallet2.creditPack({
    ownerId: "cara",
    companionTurns: 5,
    pageTurns: 1,
    transactionId: "txn-json-1",
  });
  assert.equal(dup.alreadyCredited, true);
  assert.equal(dup.companionTurnsLeft, 5);
});

test("[wallet-persist] createPostgresWalletPersistence requires client", () => {
  assert.throws(
    () => createPostgresWalletPersistence({}),
    /requires a pg-style client/
  );
});

const pack = {
  ownerId: "dawn",
  transactionId: "txn-atomic",
  companionTurns: 5.125,
  pageTurns: 2,
  meta: { packId: "test" },
};

function jsonFixture(t) {
  const jsonRoot = fs.mkdtempSync(path.join(os.tmpdir(), "them-wallet-"));
  t.after(() => fs.rmSync(jsonRoot, { recursive: true, force: true }));
  return () => createJsonPersistence({ jsonRoot });
}

for (const phase of ["claim", "apply", "acknowledge"]) {
  test(`[wallet-persist] JSON crash after ${phase} recovers exactly once on restart`, async (t) => {
    const open = jsonFixture(t);
    const adapter = open();
    const swap = adapter.compareAndSwap;
    adapter.compareAndSwap = async (options) => {
      const written = await swap(options);
      const step = options.domain === "wallet_balances" ? "apply"
        : options.expectedValue === null ? "claim" : "acknowledge";
      if (written && step === phase) throw new Error("simulated crash");
      return written;
    };
    const wallet = createWalletStore({
      persistence: createAdapterWalletPersistence({ persistence: adapter }),
    });
    await assert.rejects(wallet.creditPack(pack), /simulated crash/);
    assert.equal(wallet.hasCreditedTransaction(pack.transactionId), false);
    const persistence = createAdapterWalletPersistence({ persistence: open() });
    const restored = createWalletStore({ persistence });
    assert.deepEqual(await restored.hydrate(), { balances: 1, transactions: 1 });
    assert.equal(restored.getBalance(pack.ownerId).companionTurnsLeft, 5.125);
    assert.equal(restored.getBalance(pack.ownerId).pageTurnsLeft, 2);
    const retry = await restored.creditPack({ ...pack, companionTurns: 99 });
    assert.equal(retry.alreadyCredited, true);
    assert.equal(retry.companionTurnsLeft, 5.125);
    assert.equal(retry.companionTurnsCredited, 5.125);
    assert.equal((await persistence.getIapTransaction(pack.transactionId)).packId, "test");
    const second = createWalletStore({ persistence });
    await second.hydrate();
    assert.deepEqual(second.getBalance(pack.ownerId), restored.getBalance(pack.ownerId));
  });
}

test("[wallet-persist] JSON recovers a pending retry with original owner and amount", async (t) => {
  const open = jsonFixture(t);
  const adapter = open();
  const swap = adapter.compareAndSwap;
  adapter.compareAndSwap = async (options) => {
    const written = await swap(options);
    if (written) throw new Error("lost acknowledgement");
    return written;
  };
  const wallet = createWalletStore({
    persistence: createAdapterWalletPersistence({ persistence: adapter }),
  });
  await assert.rejects(wallet.creditPack(pack), /lost acknowledgement/);
  const persistence = createAdapterWalletPersistence({ persistence: open() });
  const retry = await createWalletStore({ persistence }).creditPack({
    ...pack, ownerId: "other", companionTurns: 99,
  });
  assert.equal(retry.alreadyCredited, true);
  assert.equal(retry.companionTurnsLeft, 0);
  assert.equal((await persistence.getBalance(pack.ownerId)).companionMilliturns, 5125);
  assert.equal(await persistence.getBalance("other"), null);
});

for (const kind of ["memory", "json", "postgres"]) {
  test(`[wallet-persist] ${kind} serializes grants, reservations, and overlapping pack credits`, async (t) => {
    const persistence = kind === "memory" ? createMemoryWalletPersistence()
      : kind === "json" ? createAdapterWalletPersistence({ persistence: jsonFixture(t)() })
        : createPostgresWalletPersistence({ client: makeFakePgClient() });
    const { ownerId } = pack;
    const wallet = createWalletStore({ persistence });
    wallet.credit({ ownerId, lane: "page", turns: 8 });
    const first = wallet.creditPack(pack);
    const reservation = wallet.reserve({ ownerId, lane: "page", estimatedTurns: 2 });
    const second = wallet.creditPack({ ...pack, transactionId: "second" });
    wallet.commit(reservation.reservationId, 400);
    wallet.credit({ ownerId, lane: "companion", turns: 3 });
    await Promise.all([first, second]);
    await wallet.flush();
    const restored = createWalletStore({ persistence });
    assert.deepEqual(await restored.hydrate(), { balances: 1, transactions: 2 });
    assert.equal(wallet.getBalance(ownerId).companionTurnsLeft, 13.25);
    assert.equal(wallet.getBalance(ownerId).pageTurnsLeft, 11);
    assert.deepEqual(restored.getBalance(ownerId), wallet.getBalance(ownerId));
    assert.equal((await persistence.getBalance(ownerId)).grantedPageMilliturns, 12000);
    const replay = await restored.creditPack({ ...pack, ownerId: "other" });
    assert.equal(replay.alreadyCredited, true);
    assert.equal(replay.companionTurnsLeft, 0);
  });
}

test("[wallet-persist] JSON preserves legacy ledger and concurrent writes from separate stores", async (t) => {
  const open = jsonFixture(t);
  const adapter = open();
  await adapter.put({ domain: "iap_transactions", key: "legacy",
    value: { ownerId: pack.ownerId, companionTurnsCredited: 10 } });
  await adapter.put({ domain: "wallet_balances", key: pack.ownerId,
    value: { companionMilliturns: 9000, grantedCompanionMilliturns: 10000 } });
  const store = () => createWalletStore({
    persistence: createAdapterWalletPersistence({ persistence: open() }),
  });
  assert.equal((await store().creditPack({ ...pack, transactionId: "legacy" })).alreadyCredited, true);
  const results = await Promise.all([pack, pack, { ...pack, transactionId: "second" }]
    .map((entry) => store().creditPack(entry)));
  assert.equal(results.filter((r) => !r.alreadyCredited).length, 2);
  const restored = store();
  assert.deepEqual(await restored.hydrate(), { balances: 1, transactions: 3 });
  assert.equal(restored.getBalance(pack.ownerId).companionTurnsLeft, 19.25);
});

test("[wallet-persist] refuses non-atomic persistence before writing a receipt", async () => {
  let called = false;
  const wallet = createWalletStore({ persistence: {
    async tryInsertIapTransaction() { called = true; return { inserted: true }; },
  } });
  await assert.rejects(wallet.creditPack(pack), /atomic/i);
  assert.equal(called, false);
});

for (const committed of [false, true]) {
  test(`[wallet-persist] PostgreSQL disconnect ${committed ? "after" : "before"} one pooled statement`, async () => {
    const client = makeFakePgClient();
    let queries = 0;
    const wallet = createWalletStore({ persistence: createPostgresWalletPersistence({
      client: {
        async query(sql, params) {
          queries++;
          if (committed) await client.query(sql, params);
          throw new Error("disconnect");
        },
      },
    }) });
    await assert.rejects(wallet.creditPack(pack), /disconnect/);
    assert.equal(queries, 1);
    const restored = createWalletStore({ persistence: createPostgresWalletPersistence({ client }) });
    const expected = committed ? 1 : 0;
    assert.deepEqual(await restored.hydrate(), { balances: expected, transactions: expected });
    const retry = await restored.creditPack(pack);
    assert.equal(retry.alreadyCredited, committed);
    assert.equal(retry.companionTurnsLeft, 5.125);
    assert.equal(retry.pageTurnsLeft, 2);
  });
}

test("[wallet-persist] JSON marker survives a lost response, spending and a later pack", async (t) => {
  const open = jsonFixture(t);
  const adapter = open();
  const swap = adapter.compareAndSwap;
  let fail = false;
  adapter.compareAndSwap = async (options) => {
    const written = await swap(options);
    if (written && fail && options.domain === "wallet_balances") {
      fail = false;
      throw new Error("lost response");
    }
    return written;
  };
  const persistence = createAdapterWalletPersistence({ persistence: adapter });
  const wallet = createWalletStore({ persistence });
  const { ownerId } = pack;
  wallet.credit({ ownerId, lane: "page", turns: 8 });
  await wallet.flush();
  fail = true;
  await assert.rejects(wallet.creditPack(pack), /lost response/);
  const reservation = wallet.reserve({ ownerId, lane: "page", estimatedTurns: 2 });
  wallet.commit(reservation.reservationId, 400);
  await wallet.creditPack({ ...pack, transactionId: "next" });
  const replay = await wallet.creditPack(pack);
  assert.equal(replay.alreadyCredited, true);
  assert.equal(replay.companionTurnsLeft, 10.25);
  assert.equal(replay.pageTurnsLeft, 11);
  const restored = createWalletStore({ persistence });
  assert.deepEqual(await restored.hydrate(), { balances: 1, transactions: 2 });
  assert.deepEqual(restored.getBalance(ownerId), wallet.getBalance(ownerId));
});

test("[wallet-persist] startup seed cannot re-credit an existing durable balance", async () => {
  const persistence = createMemoryWalletPersistence();
  const initialBalances = { dawn: { page: 4 } };
  const wallet = createWalletStore({ persistence, initialBalances });
  const first = await wallet.creditPack(pack);
  assert.equal(first.pageTurnsLeft, 6);
  const next = createWalletStore({ persistence, initialBalances });
  await next.hydrate();
  await next.flush();
  assert.equal(next.getBalance(pack.ownerId).pageTurnsLeft, 6);
  assert.equal((await persistence.getBalance(pack.ownerId)).pageMilliturns, 6000);
});

for (const committed of [false, true]) {
  test(`[wallet-persist] failed grant ${committed ? "after" : "before"} storage is reported and reconciled`, async () => {
    const persistence = createMemoryWalletPersistence();
    const adjust = persistence.adjustBalance;
    persistence.adjustBalance = async (...args) => {
      if (committed) await adjust(...args);
      throw new Error("grant interrupted");
    };
    const wallet = createWalletStore({ persistence });
    wallet.credit({ ownerId: pack.ownerId, lane: "page", turns: 3 });
    await assert.rejects(wallet.flush(), /grant interrupted/);
    assert.equal(wallet.getBalance(pack.ownerId).pageTurnsLeft, committed ? 3 : 0);
    persistence.adjustBalance = adjust;
    const credited = await wallet.creditPack(pack);
    assert.equal(credited.pageTurnsLeft, committed ? 5 : 2);
    await wallet.flush();
  });
}

for (const action of ["release", "partial commit"]) {
  test(`[wallet-persist] ${action} cannot refund an unrecorded hold`, async () => {
    const persistence = createMemoryWalletPersistence();
    const wallet = createWalletStore({ persistence, initialBalances: { dawn: { page: 4 } } });
    await wallet.flush();
    const adjust = persistence.adjustBalance;
    persistence.adjustBalance = async (owner, lane, amount, grant) => {
      if (amount === -2000) throw new Error("hold unavailable");
      return adjust(owner, lane, amount, grant);
    };
    const { reservationId } = wallet.reserve({ ownerId: "dawn", lane: "page", estimatedTurns: 2 });
    assert.equal(wallet.getBalance("dawn").pageTurnsLeft, 2);
    if (action === "release") wallet.release(reservationId);
    else wallet.commit(reservationId, 400);
    const restored = createWalletStore({ persistence });
    const flush = await Promise.allSettled([wallet.flush()]);
    await restored.hydrate();
    const expected = action === "release" ? 4 : 3;
    assert.equal(restored.getBalance("dawn").pageTurnsLeft, expected);
    assert.equal(wallet.getBalance("dawn").pageTurnsLeft, expected);
    assert.equal(flush[0].status, "fulfilled");
  });
}

for (const applied of [false, true]) {
  test(`[wallet-persist] lost settlement ${applied ? "after" : "before"} storage reconciles once`, async () => {
    const persistence = createMemoryWalletPersistence();
    const wallet = createWalletStore({ persistence, initialBalances: { dawn: { page: 4 } } });
    await wallet.flush();
    const { reservationId } = wallet.reserve({ ownerId: "dawn", lane: "page", estimatedTurns: 2 });
    await wallet.flush();
    const adjust = persistence.adjustBalance;
    persistence.adjustBalance = async (...args) => {
      if (applied) await adjust(...args);
      throw new Error("lost settlement");
    };
    wallet.commit(reservationId, 400);
    await assert.rejects(wallet.flush(), /lost settlement/);
    assert.equal(wallet.release(reservationId).released, false);
    const restored = createWalletStore({ persistence });
    await restored.hydrate();
    assert.equal(restored.getBalance("dawn").pageTurnsLeft, applied ? 3 : 4);
    assert.deepEqual(wallet.getBalance("dawn"), restored.getBalance("dawn"));
  });
}

test("[wallet-persist] active holds survive a pack refresh but do not strand turns on restart", async () => {
  const persistence = createMemoryWalletPersistence();
  const wallet = createWalletStore({ persistence, initialBalances: { dawn: { page: 4 } } });
  const { reservationId } = wallet.reserve({ ownerId: "dawn", lane: "page", estimatedTurns: 2 });
  await wallet.creditPack(pack);
  assert.equal(wallet.getBalance("dawn").pageTurnsLeft, 4);
  const restarted = createWalletStore({ persistence });
  await restarted.hydrate();
  assert.equal(restarted.getBalance("dawn").pageTurnsLeft, 6);
  wallet.release(reservationId);
  await wallet.flush();
  assert.deepEqual(wallet.getBalance("dawn"), restarted.getBalance("dawn"));
});

// Run the production handlers against a private wallet. No server or provider.
async function settlementFixture({ applied, offline = true }) {
  const persistence = createMemoryWalletPersistence();
  const wallet = createWalletStore({ persistence, initialBalances: { dawn: { page: 6 }, other: { page: 1 } } });
  await wallet.flush();
  const { getBalance, adjustBalance } = persistence;
  const writes = [];
  const reads = [];
  persistence.adjustBalance = async (...args) => {
    writes.push(args);
    if (writes.length > 1) return adjustBalance(...args);
    if (applied) await adjustBalance(...args);
    throw new Error("private settlement details");
  };
  persistence.getBalance = async (id) => {
    reads.push(id);
    if (offline) throw new Error("private database details");
    return getBalance(id);
  };
  const pages = createPageReservationStore({ walletStore: wallet });
  let read;
  mountTalkWalletRoute({ post(_path, _middleware, handler) { read = handler; } }, { walletStore: wallet });
  const page = createPageLaneTalkAdapter({
    pageReservationStore: pages, walletStore: wallet,
    handleTalkRequest: (req) => req.clementine,
  });
  const invoke = (fn, ownerId = "dawn") => fn({
    authUser: { id: ownerId },
    body: { client_transcript: "continue the scene", max_output_tokens: 400 },
  }, {
    setHeader() {},
    status(status) { return { json: (body) => ({ status, body }) }; },
  });
  return {
    wallet, writes, reads, page: () => invoke(page), balance: (id) => invoke(read, id),
    recover() { offline = false; },
    durable: () => getBalance("dawn"),
  };
}

for (const applied of [false, true]) {
  const phase = applied ? "after" : "before";
  for (const first of ["balance", "page"]) {
    test(`[wallet-persist] lost settlement ${phase} write and lost read recover on next ${first}`, async () => {
      const f = await settlementFixture({ applied });
      const hold = f.wallet.reserve({ ownerId: "dawn", lane: "page", estimatedTurns: 1 });
      const original = await f.page();
      f.wallet.commit(original.walletReservationId, 400);
      await assert.rejects(f.wallet.flush(), /private settlement/);
      const unavailable = await f[first]();
      assert.equal(unavailable.status, 503);
      assert.equal(unavailable.body.error, "wallet_unavailable");
      assert.equal((await f.balance("other")).body.pageTurnsLeft, 1);
      assert.equal(f.wallet.size(), 2);
      assert.equal(f.wallet.release(original.walletReservationId).released, false);
      f.recover();
      const expected = applied ? 4 : 5; // active hold still occupies one turn
      if (first === "balance") {
        assert.equal((await f.balance()).body.pageTurnsLeft, expected);
      }
      const next = await f.page();
      assert.ok(next.walletReservationId);
      assert.equal((await f.balance()).body.pageTurnsLeft, expected - 1);
      assert.equal(f.wallet.release(next.walletReservationId).released, true);
      assert.equal(f.wallet.release(hold.reservationId).released, true);
      assert.equal(f.wallet.getBalance("dawn").pageTurnsLeft, expected + 1);
      assert.deepEqual(f.reads, ["dawn", "dawn", "dawn"]);
      assert.equal(f.writes.length, 1);
      assert.equal((await f.durable()).pageMilliturns, (expected + 1) * 1000);
    });
  }

  test(`[wallet-persist] generation observes settlement failure ${phase} write without paying twice`, async () => {
    const f = await settlementFixture({ applied, offline: !applied });
    const clementine = await f.page();
    const warnings = [];
    let calls = 0;
    const result = await runTalkGenerate({
      req: { clementine }, rid: "private-request", logger: { warn: (line) => warnings.push(line) },
      chatModelPlan: { model: "test" }, useChatStreaming: true,
      chatSupplier: {
        async stream() { calls++; return { reply: "Writer words", usage: { outputTokens: 200 } }; },
        async chat() { calls++; throw new Error("must not repeat generation"); },
      },
    });
    assert.equal(result.rawReply, "Writer words");
    assert.equal(calls, 1);
    assert.deepEqual(result.walletSettlement, {
      ok: false, code: "wallet_settlement_unconfirmed", balanceReconciled: applied,
    });
    assert.equal(warnings.length, 1);
    assert.match(warnings[0], /wallet_settlement_unconfirmed/);
    assert.doesNotMatch(warnings[0], /private|dawn|Writer words/);
    const retry = await clementine.commitWallet(200);
    assert.equal(retry.ok, false);
    await assert.rejects(f.wallet.flush(), /private settlement/);
    assert.equal(f.writes.length, 1);
    assert.equal(f.writes[0][2], -500);
    assert.equal((await f.durable()).pageMilliturns, applied ? 5500 : 6000);
  });
}

test("[wallet-persist] concurrent Page attempts share a confirmed refresh and respect each hold", async () => {
  const f = await settlementFixture({ applied: true });
  const original = await f.page();
  const failed = original.commitWallet(400);
  const other = f.wallet.reserve({ ownerId: "other", lane: "page", estimatedTurns: 1 });
  const succeeded = f.wallet.commitAndWait(other.reservationId, 400);
  assert.equal((await failed).ok, false);
  assert.equal((await succeeded).ok, true);
  assert.throws(() => f.wallet.reserve({ ownerId: "dawn", lane: "page", estimatedTurns: 1 }),
    { code: "wallet_unavailable" });
  assert.equal(f.wallet.getBalance("dawn").pageTurnsLeft, 0);
  f.recover();
  const attempts = await Promise.all(Array.from({ length: 6 }, () => f.page()));
  assert.equal(attempts.filter((r) => r.walletReservationId).length, 5);
  assert.equal(attempts.filter((r) => r.status === 402 && r.body.error === "wallet_empty").length, 1);
  assert.equal((await f.balance()).body.pageTurnsLeft, 0);
  assert.deepEqual(f.reads, ["dawn", "dawn"]);
  assert.deepEqual(f.writes.map(([owner]) => owner), ["dawn", "other"]);
  await assert.rejects(f.wallet.flush(), /private settlement/);
});
