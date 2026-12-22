// Clementine wallet durable backends (T-wallet-postgres-persistence).
//
// Three implementations share one async contract used by createWalletStore:
//   - memory   — default for tests / no DATABASE_URL
//   - postgres — dedicated wallet_balances + iap_transactions tables
//   - adapter  — persistence_adapter domains (JSON file or persistence_* JSONB)
//
// creditPack is fail-closed on duplicate transaction_id (unique insert /
// compareAndSwap). Balances are milliturns internally.

const DOMAIN_BALANCES = "wallet_balances";
const DOMAIN_IAP = "iap_transactions";

function normalizeOwnerId(ownerId) {
  return String(ownerId || "").trim();
}

function normalizeTxnId(transactionId) {
  return String(transactionId || "").trim();
}

function emptyBalanceRow(ownerId = "") {
  return {
    ownerId: String(ownerId || ""),
    companionMilliturns: 0,
    pageMilliturns: 0,
    grantedCompanionMilliturns: 0,
    grantedPageMilliturns: 0,
  };
}

function rowFromBalanceValue(ownerId, value) {
  const v = value && typeof value === "object" ? value : {};
  return {
    ownerId: String(ownerId || v.ownerId || ""),
    companionMilliturns: Math.max(0, Math.round(Number(v.companionMilliturns) || 0)),
    pageMilliturns: Math.max(0, Math.round(Number(v.pageMilliturns) || 0)),
    grantedCompanionMilliturns: Math.max(
      0,
      Math.round(Number(v.grantedCompanionMilliturns) || 0)
    ),
    grantedPageMilliturns: Math.max(
      0,
      Math.round(Number(v.grantedPageMilliturns) || 0)
    ),
  };
}

function transactionRow(entry) {
  const transactionId = normalizeTxnId(entry?.transactionId);
  const ownerId = normalizeOwnerId(entry?.ownerId);
  if (!transactionId || !ownerId) throw new Error("iap transaction requires transactionId and ownerId");
  return {
    transactionId,
    ownerId,
    packId: entry.packId == null ? null : String(entry.packId),
    companionTurnsCredited: Math.max(0, Number(entry.companionTurnsCredited) || 0),
    pageTurnsCredited: Math.max(0, Number(entry.pageTurnsCredited) || 0),
    creditedAt: Number(entry.creditedAt) || Date.now(),
    meta: entry.meta && typeof entry.meta === "object" ? { ...entry.meta } : null,
  };
}

function applyChange(row, lane, amount, grant) {
  const key = lane === "companion" ? "companionMilliturns" : "pageMilliturns";
  const granted = lane === "companion" ? "grantedCompanionMilliturns" : "grantedPageMilliturns";
  if (row[key] + amount < 0) throw new Error("wallet balance cannot be negative");
  row[key] += amount;
  if (grant) row[granted] += amount;
  return row;
}

function applyPack(row, pack) {
  applyChange(row, "companion", pack.companionMilliturns, true);
  return applyChange(row, "page", pack.pageMilliturns, true);
}

function isUniqueViolation(err) {
  return (
    err?.code === "23505" ||
    /duplicate key|unique constraint/i.test(String(err?.message || err || ""))
  );
}

/**
 * In-memory durable backend (also the shape used when no DATABASE_URL).
 */
function createMemoryWalletPersistence() {
  /** @type {Map<string, ReturnType<typeof emptyBalanceRow>>} */
  const balances = new Map();
  /** @type {Map<string, object>} */
  const iap = new Map();

  return {
    kind: "memory",

    async listBalances() {
      return [...balances.values()].map((r) => ({ ...r }));
    },

    async getBalance(ownerId) {
      const id = normalizeOwnerId(ownerId);
      if (!id) return null;
      const row = balances.get(id);
      return row ? { ...row } : null;
    },

    async putBalance(row, { ifAbsent = false } = {}) {
      const id = normalizeOwnerId(row?.ownerId);
      if (!id) throw new Error("wallet persistence putBalance requires ownerId");
      if (ifAbsent && balances.has(id)) return { ...balances.get(id) };
      const next = rowFromBalanceValue(id, row);
      balances.set(id, next);
      return { ...next };
    },

    async adjustBalance(id, lane, amount, grant) {
      const row = applyChange(rowFromBalanceValue(id, balances.get(id)), lane, amount, grant);
      balances.set(id, row);
      return { ...row };
    },

    async creditPackAtomic(entry) {
      const transaction = transactionRow(entry);
      const { ownerId, transactionId } = transaction;
      const existing = iap.get(transactionId);
      if (existing) {
        return { alreadyCredited: true, transaction: { ...existing }, balance: await this.getBalance(ownerId) };
      }
      const balance = applyPack(rowFromBalanceValue(ownerId, balances.get(ownerId)), entry);
      // Both maps change in the same synchronous turn, after validation.
      balances.set(ownerId, balance);
      iap.set(transactionId, transaction);
      return { alreadyCredited: false, transaction: { ...transaction }, balance: { ...balance } };
    },

    async getIapTransaction(transactionId) {
      const tid = normalizeTxnId(transactionId);
      if (!tid) return null;
      const row = iap.get(tid);
      return row ? { ...row } : null;
    },

    /**
     * Insert IAP ledger row. Returns { inserted: true, row } or
     * { inserted: false, row: existing } — never double-inserts.
     */
    async tryInsertIapTransaction(entry) {
      const tid = normalizeTxnId(entry?.transactionId);
      if (!tid) throw new Error("iap transaction requires transactionId");
      if (iap.has(tid)) {
        return { inserted: false, row: { ...iap.get(tid) } };
      }
      const row = transactionRow(entry);
      iap.set(tid, row);
      return { inserted: true, row: { ...row } };
    },

    async listIapTransactions() {
      return [...iap.values()].map((r) => ({ ...r }));
    },

    async clear() {
      balances.clear();
      iap.clear();
    },
  };
}

/**
 * Postgres dedicated-table backend (migration 012).
 * @param {object} opts
 * @param {{ query: Function }} opts.client — pg Pool/Client or persistence adapter with .query
 */
function createPostgresWalletPersistence({ client } = {}) {
  if (!client || typeof client.query !== "function") {
    throw new Error(
      "createPostgresWalletPersistence requires a pg-style client with .query()"
    );
  }

  function mapBalanceRow(row) {
    if (!row) return null;
    return {
      ownerId: String(row.owner_id),
      companionMilliturns: Math.max(0, Number(row.companion_milliturns) || 0),
      pageMilliturns: Math.max(0, Number(row.page_milliturns) || 0),
      grantedCompanionMilliturns: Math.max(
        0,
        Number(row.granted_companion_milliturns) || 0
      ),
      grantedPageMilliturns: Math.max(0, Number(row.granted_page_milliturns) || 0),
    };
  }

  function mapIapRow(row) {
    if (!row) return null;
    const meta =
      row.raw_meta && typeof row.raw_meta === "object" ? row.raw_meta : {};
    return {
      transactionId: String(row.transaction_id),
      ownerId: String(row.owner_id || ""),
      packId: row.pack_id == null ? null : String(row.pack_id),
      companionTurnsCredited: Math.max(0, Number(row.companion_turns_credited) || 0),
      pageTurnsCredited: Math.max(0, Number(row.page_turns_credited) || 0),
      creditedAt: row.credited_at
        ? new Date(row.credited_at).getTime()
        : Date.now(),
      meta: Object.keys(meta).length ? meta : null,
    };
  }

  return {
    kind: "postgres",

    async listBalances() {
      const r = await client.query(
        `SELECT owner_id, companion_milliturns, page_milliturns,
                granted_companion_milliturns, granted_page_milliturns
           FROM wallet_balances`
      );
      return (r?.rows || []).map(mapBalanceRow);
    },

    async getBalance(ownerId) {
      const id = normalizeOwnerId(ownerId);
      if (!id) return null;
      const r = await client.query(
        `SELECT owner_id, companion_milliturns, page_milliturns,
                granted_companion_milliturns, granted_page_milliturns
           FROM wallet_balances WHERE owner_id = $1`,
        [id]
      );
      return mapBalanceRow(r?.rows?.[0]);
    },

    async putBalance(row, { ifAbsent = false } = {}) {
      const id = normalizeOwnerId(row?.ownerId);
      if (!id) throw new Error("wallet persistence putBalance requires ownerId");
      const next = rowFromBalanceValue(id, row);
      await client.query(
        `INSERT INTO wallet_balances (
           owner_id, companion_milliturns, page_milliturns,
           granted_companion_milliturns, granted_page_milliturns, updated_at
         ) VALUES ($1, $2, $3, $4, $5, NOW())
         ON CONFLICT (owner_id) DO UPDATE SET
           companion_milliturns = EXCLUDED.companion_milliturns,
           page_milliturns = EXCLUDED.page_milliturns,
           granted_companion_milliturns = EXCLUDED.granted_companion_milliturns,
           granted_page_milliturns = EXCLUDED.granted_page_milliturns,
           updated_at = NOW()
         WHERE NOT $6::boolean`,
        [
          next.ownerId,
          next.companionMilliturns,
          next.pageMilliturns,
          next.grantedCompanionMilliturns,
          next.grantedPageMilliturns,
          ifAbsent,
        ]
      );
      return ifAbsent ? this.getBalance(id) : next;
    },

    async adjustBalance(id, lane, amount, grant) {
      const companion = lane === "companion" ? amount : 0;
      const page = lane === "page" ? amount : 0;
      const r = await client.query(
        `INSERT INTO wallet_balances (
           owner_id, companion_milliturns, page_milliturns,
           granted_companion_milliturns, granted_page_milliturns
         ) VALUES ($1, GREATEST(0, $2::bigint), GREATEST(0, $3::bigint), $4, $5)
         ON CONFLICT (owner_id) DO UPDATE SET
           companion_milliturns = wallet_balances.companion_milliturns + $2,
           page_milliturns = wallet_balances.page_milliturns + $3,
           granted_companion_milliturns = wallet_balances.granted_companion_milliturns + $4,
           granted_page_milliturns = wallet_balances.granted_page_milliturns + $5,
           updated_at = NOW()
         RETURNING owner_id, companion_milliturns, page_milliturns,
                   granted_companion_milliturns, granted_page_milliturns`,
        [id, companion, page, grant ? companion : 0, grant ? page : 0]
      );
      return mapBalanceRow(r.rows[0]);
    },

    async getIapTransaction(transactionId) {
      const tid = normalizeTxnId(transactionId);
      if (!tid) return null;
      const r = await client.query(
        `SELECT transaction_id, owner_id, pack_id,
                companion_turns_credited, page_turns_credited,
                credited_at, raw_meta
           FROM iap_transactions WHERE transaction_id = $1`,
        [tid]
      );
      return mapIapRow(r?.rows?.[0]);
    },

    async tryInsertIapTransaction(entry) {
      const tid = normalizeTxnId(entry?.transactionId);
      if (!tid) throw new Error("iap transaction requires transactionId");
      const ownerId = normalizeOwnerId(entry.ownerId);
      const packId = entry.packId == null ? null : String(entry.packId);
      const cTurns = Math.max(0, Number(entry.companionTurnsCredited) || 0);
      const pTurns = Math.max(0, Number(entry.pageTurnsCredited) || 0);
      const creditedAtMs = Number(entry.creditedAt) || Date.now();
      const meta =
        entry.meta && typeof entry.meta === "object" ? { ...entry.meta } : {};
      try {
        const r = await client.query(
          `INSERT INTO iap_transactions (
             transaction_id, owner_id, pack_id,
             companion_turns_credited, page_turns_credited,
             credited_at, raw_meta
           ) VALUES ($1, $2, $3, $4, $5, $6, $7::jsonb)
           ON CONFLICT (transaction_id) DO NOTHING
           RETURNING transaction_id, owner_id, pack_id,
                     companion_turns_credited, page_turns_credited,
                     credited_at, raw_meta`,
          [
            tid,
            ownerId,
            packId,
            cTurns,
            pTurns,
            new Date(creditedAtMs).toISOString(),
            JSON.stringify(meta),
          ]
        );
        if (r?.rows?.[0]) {
          return { inserted: true, row: mapIapRow(r.rows[0]) };
        }
      } catch (err) {
        if (!isUniqueViolation(err)) throw err;
      }
      const existing = await this.getIapTransaction(tid);
      if (!existing) {
        const err = new Error("iap transaction conflict without existing row");
        err.code = "iap_ledger_conflict";
        throw err;
      }
      return { inserted: false, row: existing };
    },

    async listIapTransactions() {
      const r = await client.query(
        `SELECT transaction_id, owner_id, pack_id,
                companion_turns_credited, page_turns_credited,
                credited_at, raw_meta
           FROM iap_transactions`
      );
      return (r?.rows || []).map(mapIapRow);
    },

    /**
     * Atomically claim a transactionId and apply milliturn credits.
     * Fail-closed: duplicate transaction_id → { alreadyCredited: true }.
     */
    async creditPackAtomic(entry) {
      const transaction = transactionRow(entry);
      const { ownerId, transactionId } = transaction;
      // A pool can choose a different connection on each query. One statement
      // makes the ledger insert and the two lane credits a single commit.
      const result = await client.query(
        `WITH claimed AS (
           INSERT INTO iap_transactions (
             transaction_id, owner_id, pack_id, companion_turns_credited,
             page_turns_credited, credited_at, raw_meta
           ) VALUES ($1, $2, $3, $4, $5, $6, $7::jsonb)
           ON CONFLICT (transaction_id) DO NOTHING
           RETURNING owner_id
         )
         INSERT INTO wallet_balances (
           owner_id, companion_milliturns, page_milliturns,
           granted_companion_milliturns, granted_page_milliturns
         )
         SELECT owner_id, $8::bigint, $9::bigint, $8, $9 FROM claimed
         ON CONFLICT (owner_id) DO UPDATE SET
           companion_milliturns = wallet_balances.companion_milliturns + EXCLUDED.companion_milliturns,
           page_milliturns = wallet_balances.page_milliturns + EXCLUDED.page_milliturns,
           granted_companion_milliturns = wallet_balances.granted_companion_milliturns + EXCLUDED.granted_companion_milliturns,
           granted_page_milliturns = wallet_balances.granted_page_milliturns + EXCLUDED.granted_page_milliturns,
           updated_at = NOW()
         RETURNING owner_id, companion_milliturns, page_milliturns,
                   granted_companion_milliturns, granted_page_milliturns`,
        [
          transactionId, ownerId, transaction.packId, transaction.companionTurnsCredited,
          transaction.pageTurnsCredited, new Date(transaction.creditedAt).toISOString(),
          JSON.stringify(transaction.meta || {}), entry.companionMilliturns, entry.pageMilliturns,
        ]
      );
      if (result.rows[0]) {
        return { alreadyCredited: false, transaction, balance: mapBalanceRow(result.rows[0]) };
      }
      const existing = await this.getIapTransaction(transactionId);
      if (!existing) throw new Error("iap transaction conflict without existing row");
      return { alreadyCredited: true, transaction: existing, balance: await this.getBalance(ownerId) };
    },

    async clear() {
      await client.query("DELETE FROM iap_transactions");
      await client.query("DELETE FROM wallet_balances");
    },
  };
}

/**
 * persistence_adapter-backed backend (JSON file locally; also usable in tests).
 * Domains: wallet_balances, iap_transactions (must be in KNOWN_DOMAINS).
 */
function createAdapterWalletPersistence({ persistence } = {}) {
  if (!persistence || typeof persistence.get !== "function") {
    throw new Error(
      "createAdapterWalletPersistence requires a persistence adapter"
    );
  }

  async function listRows(domain) {
    const rows = [];
    let afterKey = "";
    while (true) {
      const page = await persistence.list({ domain, afterKey, limit: 10_000 });
      rows.push(...page);
      if (page.length < 10_000) return rows;
      afterKey = page.at(-1).key;
    }
  }

  const receipt = (key) => persistence.get({ domain: DOMAIN_IAP, key });
  const balance = (key) => persistence.get({ domain: DOMAIN_BALANCES, key });

  // The ledger claims each ID globally. A single marker in the owner's balance
  // proves that both lanes changed, even if the process died before acknowledgement.
  async function acknowledge(key) {
    const row = await receipt(key);
    if (!row) throw new Error("missing wallet receipt");
    if (!row.pending) return;
    const { pending, ...completed } = row;
    const ok = await persistence.compareAndSwap({
      domain: DOMAIN_IAP, key, expectedValue: row, value: completed,
    });
    if (!ok && (await receipt(key))?.pending) throw new Error("wallet receipt conflict");
  }

  async function updateBalance(id, change, transactionId = null) {
    for (let attempt = 0; attempt < 64; attempt += 1) {
      const current = await balance(id);
      const marker = current?.appliedTransactionId;
      if (transactionId) {
        if (marker === transactionId) {
          await acknowledge(transactionId);
          return rowFromBalanceValue(id, current);
        }
        // Never replace the previous proof while its receipt is pending.
        if (marker) await acknowledge(marker);
        // Recheck after reading the balance so a racing recovery cannot replay
        // an older claim after a subsequent pack has replaced its marker.
        if (!(await receipt(transactionId))?.pending) return rowFromBalanceValue(id, current);
      }
      const next = change(rowFromBalanceValue(id, current));
      const value = { ...next, updatedAt: Date.now(), appliedTransactionId: transactionId || marker || null };
      const written = await persistence.compareAndSwap({
        domain: DOMAIN_BALANCES, key: id, expectedValue: current, value,
      });
      if (!written) continue;
      if (transactionId) await acknowledge(transactionId);
      return next;
    }
    throw new Error("wallet balance update conflict");
  }

  async function recover(key, entry) {
    if (entry.pending) {
      await updateBalance(entry.ownerId, (row) => applyPack(row, entry.pending), key);
    }
  }

  return {
    kind: "adapter",

    async recoverPendingCredits() {
      for (const { key, value } of await listRows(DOMAIN_IAP)) {
        if (value.pending) await recover(key, value);
      }
    },

    async listBalances() {
      return (await listRows(DOMAIN_BALANCES)).map((r) => rowFromBalanceValue(r.key, r.value));
    },

    async getBalance(ownerId) {
      const id = normalizeOwnerId(ownerId);
      if (!id) return null;
      const value = await balance(id);
      return value == null ? null : rowFromBalanceValue(id, value);
    },

    async putBalance(row, { ifAbsent = false } = {}) {
      const id = normalizeOwnerId(row?.ownerId);
      if (!id) throw new Error("wallet persistence putBalance requires ownerId");
      const next = rowFromBalanceValue(id, row);
      if (!ifAbsent) return updateBalance(id, () => next);
      const created = await persistence.compareAndSwap({
        domain: DOMAIN_BALANCES, key: id, expectedValue: null, value: next,
      });
      return created ? next : this.getBalance(id);
    },

    async adjustBalance(id, lane, amount, grant) {
      return updateBalance(id, (row) => applyChange(row, lane, amount, grant));
    },

    async creditPackAtomic(entry) {
      const transaction = transactionRow(entry);
      const { ownerId, transactionId } = transaction;
      if (ownerId === "__proto__" || transactionId === "__proto__") throw new Error("invalid wallet key");
      await balance(ownerId); // Validate the adapter key before recording a claim.
      const pending = {
        companionMilliturns: entry.companionMilliturns,
        pageMilliturns: entry.pageMilliturns,
      };
      const value = { ...transaction, pending };
      const claimed = await persistence.compareAndSwap({
        domain: DOMAIN_IAP, key: transactionId, expectedValue: null, value,
      });
      const original = claimed ? value : await receipt(transactionId);
      if (!original) throw new Error("iap transaction conflict without existing row");
      await recover(transactionId, original);
      return {
        alreadyCredited: !claimed,
        transaction: transactionRow({ ...original, transactionId }),
        balance: await this.getBalance(ownerId),
      };
    },

    async getIapTransaction(transactionId) {
      const tid = normalizeTxnId(transactionId);
      if (!tid) return null;
      const value = await receipt(tid);
      return value && !value.pending ? transactionRow({ ...value, transactionId: tid }) : null;
    },

    async tryInsertIapTransaction(entry) {
      const row = transactionRow(entry);
      const inserted = await persistence.compareAndSwap({
        domain: DOMAIN_IAP, key: row.transactionId, expectedValue: null, value: row,
      });
      return { inserted, row: inserted ? row : await this.getIapTransaction(row.transactionId) };
    },

    async listIapTransactions() {
      return (await listRows(DOMAIN_IAP))
        .filter(({ value }) => !value.pending)
        .map(({ key, value }) => transactionRow({ ...value, transactionId: key }));
    },

    async clear() {
      if (typeof persistence.clear === "function") {
        await persistence.clear({ domain: DOMAIN_BALANCES });
        await persistence.clear({ domain: DOMAIN_IAP });
      }
    },
  };
}

/**
 * Factory: postgres client → dedicated tables; persistence adapter → domains;
 * otherwise memory.
 */
function createWalletPersistence({
  databaseUrl = process.env.DATABASE_URL || "",
  pgClient = null,
  persistence = null,
} = {}) {
  if (pgClient || (persistence && typeof persistence.query === "function" && persistence.kind === "postgres")) {
    return createPostgresWalletPersistence({
      client: pgClient || persistence,
    });
  }
  if (persistence && typeof persistence.get === "function") {
    return createAdapterWalletPersistence({ persistence });
  }
  if (databaseUrl) {
    // Caller should pass a live client; without one, fall back to memory
    // so boot without a pool still works in tests.
    return createMemoryWalletPersistence();
  }
  return createMemoryWalletPersistence();
}

export {
  DOMAIN_BALANCES,
  DOMAIN_IAP,
  emptyBalanceRow,
  createMemoryWalletPersistence,
  createPostgresWalletPersistence,
  createAdapterWalletPersistence,
  createWalletPersistence,
};
