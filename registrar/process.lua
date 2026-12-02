--[[
  GCX-Registry-v1
  ===============
  The canonical ownership and provenance ledger for Aeternum Assets.
  Deployed once. Never replaced. Source of truth lives here, not Firestore.

  Architecture overview:
    - Each Aeternum Asset has a unique gcxId (e.g. GCX-AETR-0042).
    - The asset's bytes live on Arweave (arweaveTx). The metadata sidecar lives
      on Arweave (codexTx). This process tracks who owns the asset and the
      full chain of transfers, plus the perceptual + soulmark hashes used by
      the verification recovery layer (PPP).
    - Trades go through ephemeral escrow processes spawned per-trade. The
      escrow becomes the temporary owner, then transfers to the buyer on
      settlement. Cancellation returns ownership to the seller.

  Authority model (v1):
    - The deploying wallet (ao.env.Process.Owner) is the initial Authority.
    - Authorities can call Register and AddAuthority/RemoveAuthority.
    - In v1 we operate this as a single Metavolve-controlled key. Multi-sig
      governance is a v2 concern (a separate Authority process can vote).

  License model (v1):
    - On Transfer, the buyer inherits the full UDL grant the seller held.
    - Per-trade carve-outs (e.g. limited commercial license) are v2.
    - License terms are stored verbatim from registration; never mutated.

  Hashes:
    - soulmark: SHA-256 of canonical Golden Codex JSON. Exact match.
    - phash:    256-bit perceptual hash (LSH 16x4 bands stored externally
                for fast nearest-neighbor; we keep the full hash here for
                verification roundtrip).
]]--

local json = require('json')

-- ---------------------------------------------------------------------------
-- State (persisted across messages by the AO runtime)
-- ---------------------------------------------------------------------------

SchemaVersion   = SchemaVersion   or 'GCX-Registry-v1.0'
Name            = Name            or 'Golden Codex Registry'
Ticker          = Ticker          or 'GCX-REG'

-- Core ownership and provenance
Owners          = Owners          or {}   -- gcxId -> ar_address
Provenance      = Provenance      or {}   -- gcxId -> { registration snapshot, never mutated }
License         = License         or {}   -- gcxId -> { udl tags ... }
Transfers       = Transfers       or {}   -- gcxId -> [ { from, to, ts, ... } ]
Amendments      = Amendments      or {}   -- gcxId -> [ { ts, by, kind, fields, note }, ... ]
Frozen          = Frozen          or {}   -- gcxId -> bool (emergency freeze)

-- Authority and accounting
Authorities     = Authorities     or { [ao.env.Process.Owner] = true }
TotalRegistered = TotalRegistered or 0
ActiveEscrows   = ActiveEscrows   or {}   -- gcxId -> escrowPid (during a trade)

-- Uniqueness indexes — substrate-enforced refusal of duplicate registrations.
-- The AO Registrar is the floor: even if a third-party Authority were ever
-- delegated, they could not bypass these checks. Studio-side pre-flight in
-- the website is a UX optimization on top of this floor, not a substitute.
SoulmarkToGcxId = SoulmarkToGcxId or {}   -- soulmark -> gcxId  (exact)
PhashToGcxId    = PhashToGcxId    or {}   -- phash    -> gcxId  (exact)

-- Career caps — per-collection lifetime ceiling. Set once via SetCollectionCap
-- (Authority-only). The substrate refuses to register past the cap. Public via
-- CollectionInfo so anyone can verify the count + cap.
CollectionCaps    = CollectionCaps    or {}   -- collection -> integer cap
CollectionCounts  = CollectionCounts  or {}   -- collection -> current count
CollectionCreator = CollectionCreator or {}   -- collection -> display creator name

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

local function reply(msg, action, data, extraTags)
  local tags = { Action = action }
  if extraTags then
    for k, v in pairs(extraTags) do tags[k] = v end
  end
  ao.send({
    Target = msg.From,
    Tags   = tags,
    Data   = type(data) == 'string' and data or json.encode(data or {}),
  })
end

local function err(msg, code, message)
  reply(msg, 'Error', { code = code, message = message })
end

local function isAuthority(addr)
  return Authorities[addr] == true
end

local function isOwner(gcxId, addr)
  return Owners[gcxId] ~= nil and Owners[gcxId] == addr
end

local function isActiveEscrowFor(gcxId, addr)
  return ActiveEscrows[gcxId] ~= nil and ActiveEscrows[gcxId] == addr
end

-- Arweave/AO txids are exactly 43 base64url chars ([A-Za-z0-9_-]). Refuses
-- 'pending:'..soulmark placeholders and vtx-/ttx- synthetic test ids that
-- previously reached write-once Provenance (223 records; census 2026-07-06).
-- Lua patterns have no {43} quantifier, so length is checked separately;
-- %w = alphanumeric, %- = literal hyphen inside the class.
-- DEPLOY NOTE: this guard binds ONLY once this file is Eval'd onto the live
-- AO process (Tad-gated operation; NOT part of this change). Until that Eval,
-- the Node-side guard in register-api server.js is the operative one.
local function isValidTxid(v)
  if type(v) ~= 'string' or #v ~= 43 then return false end
  if v:match('^[%w_%-]+$') == nil then return false end
  if v:sub(1, 4) == 'vtx-' or v:sub(1, 4) == 'ttx-' then return false end
  return true
end

-- HyperBEAM's HTTP-message codec normalizes tag names: multi-cap names like
-- "AssetId" arrive as "Assetid" (only the first letter stays capital). We
-- look up tags forgivingly: try the literal name first, then the HTTP-norm
-- variant, then a kebab-case variant. This keeps the on-the-wire shape
-- compatible with both ANS-104 (raw) and httpsig (normalized) routes.
local function lookupTag(tags, name)
  if tags == nil then return nil end
  local v = tags[name]
  if v ~= nil and v ~= '' then return v end
  -- HTTP normalization: AssetId -> Assetid
  if #name > 1 then
    local norm = name:sub(1,1) .. name:sub(2):lower()
    v = tags[norm]
    if v ~= nil and v ~= '' then return v end
  end
  -- kebab-case: AssetId -> Asset-Id
  local kebab = name:gsub('([a-z])([A-Z])', '%1-%2')
  if kebab ~= name then
    v = tags[kebab]
    if v ~= nil and v ~= '' then return v end
  end
  return nil
end

local function requireTag(msg, name)
  local v = lookupTag(msg.Tags, name)
  if v == nil or v == '' then
    err(msg, 'MISSING_TAG', 'Required tag missing: ' .. name)
    return nil
  end
  return v
end

local function optionalTag(msg, name)
  return lookupTag(msg.Tags, name)
end

-- Real wall-clock time on AO comes from the scheduler-stamped msg.Timestamp
-- (milliseconds since epoch). os.time() returns process-uptime seconds, which
-- renders as "1970-01-01T00:00:10Z" — confusing and useless for provenance.
-- We accept msg as argument and fall back to os.time() only if not provided.
local function nowIso(msg)
  local ts
  if msg ~= nil then
    ts = msg.Timestamp
            or (msg.Tags and (msg.Tags.Timestamp or msg.Tags.Block_Timestamp))
            or (msg['Block-Timestamp'])
  end
  local n = tonumber(ts)
  if n and n > 0 then
    -- AO scheduler timestamps are ms; legacy seconds-paths just pass through.
    if n > 1e12 then n = math.floor(n / 1000) end
    return os.date('!%Y-%m-%dT%H:%M:%SZ', n)
  end
  return os.date('!%Y-%m-%dT%H:%M:%SZ')
end

local function countKeys(t)
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n
end

local function appendTransfer(gcxId, entry)
  Transfers[gcxId] = Transfers[gcxId] or {}
  table.insert(Transfers[gcxId], entry)
end

-- ---------------------------------------------------------------------------
-- Handlers: read-only
-- ---------------------------------------------------------------------------

Handlers.add('Info',
  Handlers.utils.hasMatchingTag('Action', 'Info'),
  function(msg)
    reply(msg, 'Info-Response', {
      schema_version    = SchemaVersion,
      name              = Name,
      ticker            = Ticker,
      total_registered  = TotalRegistered,
      authority_count   = countKeys(Authorities),
      active_escrows    = countKeys(ActiveEscrows),
    })
  end
)

Handlers.add('OwnerOf',
  Handlers.utils.hasMatchingTag('Action', 'OwnerOf'),
  function(msg)
    local gcxId = requireTag(msg, 'AssetId'); if not gcxId then return end
    reply(msg, 'OwnerOf-Response', {
      asset_id = gcxId,
      owner    = Owners[gcxId],
      exists   = Owners[gcxId] ~= nil,
    })
  end
)

Handlers.add('AssetsOf',
  Handlers.utils.hasMatchingTag('Action', 'AssetsOf'),
  function(msg)
    -- Mirror the Register handler's alias chain: a client-sent "Owner" tag is
    -- stripped by HyperBEAM (it collides with the protocol-level signer field),
    -- so register-api forwards the queried address as "AssetOwner". Read that
    -- first, then the "Recipient"/"Owner" synonyms, then fall back to the signer.
    -- Without this, /assets-of/:addr always answered for msg.From (the Authority
    -- signer), ignoring its address parameter.
    local owner = optionalTag(msg, "AssetOwner")
               or optionalTag(msg, "Recipient")
               or optionalTag(msg, "Owner")
               or msg.From
    local list = {}
    for gcxId, addr in pairs(Owners) do
      if addr == owner then table.insert(list, gcxId) end
    end
    reply(msg, 'AssetsOf-Response', { owner = owner, assets = list, count = #list })
  end
)

Handlers.add('Provenance',
  Handlers.utils.hasMatchingTag('Action', 'Provenance'),
  function(msg)
    local gcxId = requireTag(msg, 'AssetId'); if not gcxId then return end
    if not Provenance[gcxId] then
      err(msg, 'NOT_FOUND', 'No record for ' .. gcxId)
      return
    end
    reply(msg, 'Provenance-Response', {
      asset_id    = gcxId,
      owner       = Owners[gcxId],
      provenance  = Provenance[gcxId],   -- registration snapshot, never mutated
      license     = License[gcxId],
      transfers   = Transfers[gcxId] or {},
      amendments  = Amendments[gcxId] or {},   -- owner-authored updates layered over the snapshot
      frozen      = Frozen[gcxId] or false,
      escrow_pid  = ActiveEscrows[gcxId],
    })
  end
)

Handlers.add('Verify',
  Handlers.utils.hasMatchingTag('Action', 'Verify'),
  function(msg)
    local hash     = requireTag(msg, 'Hash');     if not hash then return end
    local hashType = optionalTag(msg, "HashType") or 'soulmark'
    local field    = (hashType == 'phash') and 'phash' or 'soulmark'
    for gcxId, prov in pairs(Provenance) do
      if prov[field] == hash then
        reply(msg, 'Verify-Response', {
          matched     = true,
          asset_id    = gcxId,
          owner       = Owners[gcxId],
          arweave_tx  = prov.arweave_tx,
          codex_tx    = prov.codex_tx,
          hash_type   = hashType,
        })
        return
      end
    end
    reply(msg, 'Verify-Response', { matched = false, hash = hash, hash_type = hashType })
  end
)

-- ---------------------------------------------------------------------------
-- Handlers: write (registration)
-- ---------------------------------------------------------------------------

Handlers.add('Register',
  Handlers.utils.hasMatchingTag('Action', 'Register'),
  function(msg)
    if not isAuthority(msg.From) then
      err(msg, 'UNAUTHORIZED', 'Only Authorities can Register'); return
    end

    local gcxId      = requireTag(msg, 'AssetId');     if not gcxId then return end
    local arweaveTx  = requireTag(msg, 'ArweaveTx');   if not arweaveTx then return end
    local codexTx    = requireTag(msg, 'CodexTx');     if not codexTx then return end
    local soulmark   = requireTag(msg, 'Soulmark');    if not soulmark then return end

    -- Txid shape floor: placeholders/synthetics must never enter write-once
    -- state. See isValidTxid for the Eval-gated deploy note.
    if not isValidTxid(arweaveTx) then
      err(msg, 'INVALID_TXID', 'ArweaveTx must be 43 base64url chars [A-Za-z0-9_-], got: ' .. arweaveTx)
      return
    end
    if not isValidTxid(codexTx) then
      err(msg, 'INVALID_TXID', 'CodexTx must be 43 base64url chars [A-Za-z0-9_-], got: ' .. codexTx)
      return
    end
    -- "Owner" tag collides with HyperBEAM's protocol-level top-level Owner
    -- field (the signer address), which gets stripped from msg.Tags. We
    -- accept "AssetOwner" as the primary name and fall back to "Owner" for
    -- the legacy tag and to "Recipient" as a synonym.
    local owner      = optionalTag(msg, 'AssetOwner')
                    or optionalTag(msg, 'Recipient')
                    or optionalTag(msg, 'Owner')
    if not owner or owner == '' then
      err(msg, 'MISSING_TAG', 'Required tag missing: AssetOwner (or Recipient/Owner)')
      return
    end

    -- Already-registered id. Idempotent re-register is a no-op success ONLY for
    -- the SAME owner. A DIFFERENT incoming owner means an AssetId collision
    -- across owners — refuse (Nack) rather than silently no-op into someone
    -- else's record, which would be silent ownership confusion (C2, 2026-06-07).
    if Provenance[gcxId] then
      local existingOwner = Owners[gcxId]
      if existingOwner ~= nil and existingOwner ~= owner then
        reply(msg, 'Register-Conflict', {
          code               = 'DUPLICATE_GCXID_CROSS_OWNER',
          kind               = 'gcxid',
          attempted_asset_id = gcxId,
          conflicting_gcx_id = gcxId,
          existing_owner     = existingOwner,
          registered_at      = Provenance[gcxId].registered_at,
          message            = 'AssetId ' .. gcxId .. ' already registered to a different owner',
        })
        return
      end
      reply(msg, 'Register-Response', {
        asset_id    = gcxId,
        idempotent  = true,
        already_at  = Provenance[gcxId].registered_at,
      })
      return
    end

    -- Uniqueness floor 1/2: soulmark collision. Same canonical Codex JSON =
    -- same work. Registry refuses; reply with the conflicting gcxId so the
    -- client can surface "view existing record".
    local existingByMark = SoulmarkToGcxId[soulmark]
    if existingByMark and existingByMark ~= gcxId then
      reply(msg, 'Register-Conflict', {
        code                = 'DUPLICATE_SOULMARK',
        kind                = 'soulmark',
        attempted_asset_id  = gcxId,
        conflicting_gcx_id  = existingByMark,
        existing_owner      = Owners[existingByMark],
        registered_at       = Provenance[existingByMark] and Provenance[existingByMark].registered_at,
        message             = 'Soulmark already registered to ' .. existingByMark,
      })
      return
    end

    -- Uniqueness floor 2/2: pHash exact collision. Catches re-encoded copies
    -- with identical perceptual hash. Fuzzy similarity (Hamming distance)
    -- stays in the Studio pre-flight; the substrate floor is exact-match.
    local pHash = optionalTag(msg, "Phash")
    if pHash and pHash ~= '' then
      local existingByPhash = PhashToGcxId[pHash]
      if existingByPhash and existingByPhash ~= gcxId then
        reply(msg, 'Register-Conflict', {
          code                = 'DUPLICATE_PHASH',
          kind                = 'phash',
          attempted_asset_id  = gcxId,
          conflicting_gcx_id  = existingByPhash,
          existing_owner      = Owners[existingByPhash],
          registered_at       = Provenance[existingByPhash] and Provenance[existingByPhash].registered_at,
          message             = 'Perceptual hash already registered to ' .. existingByPhash,
        })
        return
      end
    end

    -- Career cap: if a Collection tag is present and that collection has a
    -- registered cap, refuse past the cap. Collections without a cap are
    -- unlimited (the cap is opt-in per collection, set by Authority via
    -- SetCollectionCap).
    local collection = optionalTag(msg, "Collection")
    if collection and collection ~= '' then
      local cap = CollectionCaps[collection]
      if cap then
        local currentCount = CollectionCounts[collection] or 0
        if currentCount >= cap then
          reply(msg, 'Register-Conflict', {
            code               = 'COLLECTION_CAP_REACHED',
            kind               = 'cap',
            attempted_asset_id = gcxId,
            collection         = collection,
            cap                = cap,
            count              = currentCount,
            message            = 'Collection ' .. collection .. ' has reached its career cap of ' .. cap,
          })
          return
        end
      end
    end

    local prov = {
      creator        = optionalTag(msg, "Creator") or owner,
      title          = optionalTag(msg, "Title"),
      arweave_tx     = arweaveTx,
      codex_tx       = codexTx,
      soulmark       = soulmark,
      phash          = pHash,
      c2pa_head      = optionalTag(msg, "C2paHead"),
      registered_at  = nowIso(msg),
      registered_by  = msg.From,
      schema         = optionalTag(msg, "Schema") or 'gcx-visual-1.0',
      collection     = collection,
    }

    local lic = nil
    if msg.Data and msg.Data ~= '' then
      local ok, decoded = pcall(json.decode, msg.Data)
      if ok and type(decoded) == 'table' and decoded.license then
        lic = decoded.license
      end
    end

    Provenance[gcxId] = prov
    License[gcxId]    = lic or { access = 'public', commercial = 'allowed', derivation = 'allowed-with-credit' }
    Owners[gcxId]     = owner
    Transfers[gcxId]  = { { event = 'register', to = owner, ts = nowIso(msg), arweave_tx = arweaveTx } }
    TotalRegistered   = TotalRegistered + 1

    -- Populate uniqueness indexes for O(1) future collision checks.
    SoulmarkToGcxId[soulmark] = gcxId
    if pHash and pHash ~= '' then PhashToGcxId[pHash] = gcxId end

    -- Increment per-collection counter.
    if collection and collection ~= '' then
      CollectionCounts[collection] = (CollectionCounts[collection] or 0) + 1
    end

    reply(msg, 'Register-Response', {
      asset_id        = gcxId,
      owner           = owner,
      arweave_tx      = arweaveTx,
      total           = TotalRegistered,
      collection      = collection,
      collection_cap  = collection and CollectionCaps[collection] or nil,
      collection_count = collection and CollectionCounts[collection] or nil,
    })
  end
)

-- ---------------------------------------------------------------------------
-- Handlers: write (transfer + escrow)
-- ---------------------------------------------------------------------------

Handlers.add('Transfer',
  Handlers.utils.hasMatchingTag('Action', 'Transfer'),
  function(msg)
    local gcxId     = requireTag(msg, 'AssetId');   if not gcxId then return end
    local recipient = requireTag(msg, 'Recipient'); if not recipient then return end

    if not Owners[gcxId] then
      err(msg, 'NOT_FOUND', 'Asset not registered: ' .. gcxId); return
    end
    if Frozen[gcxId] then
      err(msg, 'FROZEN', 'Asset is frozen: ' .. gcxId); return
    end

    -- Authorized callers: current owner, OR the active escrow process for this asset.
    local isOwnerCaller   = isOwner(gcxId, msg.From)
    local isEscrowCaller  = isActiveEscrowFor(gcxId, msg.From)
    if not (isOwnerCaller or isEscrowCaller) then
      err(msg, 'UNAUTHORIZED', 'Only owner or active escrow can Transfer'); return
    end

    local from = Owners[gcxId]
    Owners[gcxId] = recipient

    -- If this transfer is the escrow settling, clear the active-escrow marker.
    if isEscrowCaller then
      ActiveEscrows[gcxId] = nil
    end

    appendTransfer(gcxId, {
      event       = isEscrowCaller and 'escrow_settle' or 'direct_transfer',
      from        = from,
      to          = recipient,
      ts          = nowIso(msg),
      escrow_pid  = isEscrowCaller and msg.From or nil,
      price       = optionalTag(msg, "Price"),
      currency    = optionalTag(msg, "Currency"),
      note        = optionalTag(msg, "Note"),
    })

    reply(msg, 'Transfer-Response', {
      asset_id  = gcxId,
      from      = from,
      to        = recipient,
      via       = isEscrowCaller and 'escrow' or 'direct',
    })
  end
)

-- Force-Settle: Authority-driven settlement of an active escrow. Required for
-- HyperBEAM nodes where the cross-process push device is not reliably
-- forwarding the escrow's emitted Transfer message. The escrow must be the
-- recorded ActiveEscrow for the asset (so this preserves the trust gate that
-- OpenEscrow placed on the asset). Authority signs and supplies the buyer
-- recipient. The escrow's lifecycle on its own process is unchanged.
--
-- This handler is also useful as an emergency settle path for stuck escrows.
Handlers.add('Force-Settle',
  Handlers.utils.hasMatchingTag('Action', 'Force-Settle'),
  function(msg)
    if not isAuthority(msg.From) then
      err(msg, 'UNAUTHORIZED', 'Only Authorities can Force-Settle'); return
    end
    local gcxId     = requireTag(msg, 'AssetId');   if not gcxId then return end
    local recipient = requireTag(msg, 'Recipient'); if not recipient then return end
    if not Owners[gcxId] then
      err(msg, 'NOT_FOUND', 'Asset not registered: ' .. gcxId); return
    end
    if Frozen[gcxId] then
      err(msg, 'FROZEN', 'Asset is frozen: ' .. gcxId); return
    end
    local escrowPid = ActiveEscrows[gcxId]
    if not escrowPid then
      err(msg, 'NO_ACTIVE_ESCROW', 'No active escrow for ' .. gcxId); return
    end

    local from = Owners[gcxId]
    Owners[gcxId] = recipient
    ActiveEscrows[gcxId] = nil

    appendTransfer(gcxId, {
      event       = 'escrow_settle',
      from        = from,
      to          = recipient,
      ts          = nowIso(msg),
      escrow_pid  = escrowPid,
      price       = optionalTag(msg, "Price"),
      currency    = optionalTag(msg, "Currency"),
      note        = optionalTag(msg, "Note"),
      forced_by   = msg.From,
    })

    reply(msg, 'Force-Settle-Response', {
      asset_id    = gcxId,
      from        = from,
      to          = recipient,
      escrow_pid  = escrowPid,
      via         = 'authority_force_settle',
    })
  end
)

Handlers.add('OpenEscrow',
  Handlers.utils.hasMatchingTag('Action', 'OpenEscrow'),
  function(msg)
    local gcxId     = requireTag(msg, 'AssetId');   if not gcxId then return end
    local escrowPid = requireTag(msg, 'EscrowPid'); if not escrowPid then return end

    if not Owners[gcxId] then
      err(msg, 'NOT_FOUND', 'Asset not registered: ' .. gcxId); return
    end
    if Frozen[gcxId] then
      err(msg, 'FROZEN', 'Asset is frozen: ' .. gcxId); return
    end
    if not isOwner(gcxId, msg.From) then
      err(msg, 'UNAUTHORIZED', 'Only owner can OpenEscrow'); return
    end
    if ActiveEscrows[gcxId] then
      err(msg, 'ESCROW_ACTIVE', 'Asset already in escrow: ' .. ActiveEscrows[gcxId]); return
    end

    local seller = Owners[gcxId]
    Owners[gcxId] = escrowPid
    ActiveEscrows[gcxId] = escrowPid

    appendTransfer(gcxId, {
      event       = 'escrow_open',
      from        = seller,
      to          = escrowPid,
      ts          = nowIso(msg),
      escrow_pid  = escrowPid,
      price       = optionalTag(msg, "Price"),
      currency    = optionalTag(msg, "Currency"),
      expires_at  = optionalTag(msg, "ExpiresAt"),
    })

    reply(msg, 'OpenEscrow-Response', {
      asset_id   = gcxId,
      escrow_pid = escrowPid,
      seller     = seller,
    })
  end
)

Handlers.add('Cancel',
  Handlers.utils.hasMatchingTag('Action', 'Cancel'),
  function(msg)
    local gcxId = requireTag(msg, 'AssetId'); if not gcxId then return end
    if not ActiveEscrows[gcxId] then
      err(msg, 'NO_ACTIVE_ESCROW', 'No active escrow for ' .. gcxId); return
    end
    -- Authorized callers: the active escrow process (normal cancel path) OR
    -- an Authority (admin escape hatch for stuck/broken escrows). The latter
    -- is rare but necessary — without it a broken escrow PID would lock the
    -- asset forever.
    local isEscrowCaller   = msg.From == ActiveEscrows[gcxId]
    local isAuthorityCaller = isAuthority(msg.From)
    if not (isEscrowCaller or isAuthorityCaller) then
      err(msg, 'UNAUTHORIZED', 'Only the active escrow or an Authority can Cancel'); return
    end

    local seller = optionalTag(msg, "ReturnTo")
    if not seller or seller == '' then
      -- Fall back to the seller recorded at escrow_open time.
      local history = Transfers[gcxId] or {}
      for i = #history, 1, -1 do
        if history[i].event == 'escrow_open' then
          seller = history[i].from
          break
        end
      end
    end
    if not seller then
      err(msg, 'NO_RETURN_TARGET', 'Cannot determine seller to return to'); return
    end

    local closingEscrowPid = ActiveEscrows[gcxId]
    Owners[gcxId] = seller
    ActiveEscrows[gcxId] = nil

    appendTransfer(gcxId, {
      event       = isAuthorityCaller and 'escrow_force_cancel' or 'escrow_cancel',
      from        = msg.From,
      to          = seller,
      ts          = nowIso(msg),
      escrow_pid  = closingEscrowPid or msg.From,
      reason      = optionalTag(msg, "Reason"),
      forced_by   = isAuthorityCaller and msg.From or nil,
    })

    reply(msg, 'Cancel-Response', { asset_id = gcxId, returned_to = seller })
  end
)

-- ---------------------------------------------------------------------------
-- Handlers: write (amendments — owner-authored, append-only)
-- ---------------------------------------------------------------------------
--
-- Amendment is the differentiator. NFTs lock metadata at mint; ERC-4906 metadata
-- updates require contract-level support and rewrite the URI. AO lets the
-- current owner append to provenance forever without ever rewriting the
-- registration snapshot or the transfer chain. Each amendment is itself an
-- immutable AO message; the log is append-only.
--
-- Use cases:
--   - Owner appends an exhibition to the work's history (Kind: "exhibition")
--   - Owner attaches a condition report after restoration (Kind: "condition_report")
--   - Owner adds a previously-unknown attribution (Kind: "attribution_update")
--   - Owner clarifies licensing for a derivative use (Kind: "license_clarification")
--   - Owner attaches an updated C2PA assertion (Kind: "c2pa_update")
--   - Owner adds a new media surrogate, e.g. a higher-res scan (Kind: "media_addition")
--
-- The original Register snapshot in Provenance[gcxId] is never mutated.
-- Clients render the current view by overlaying amendments on the snapshot.

Handlers.add('Amend',
  Handlers.utils.hasMatchingTag('Action', 'Amend'),
  function(msg)
    local gcxId = requireTag(msg, 'AssetId'); if not gcxId then return end
    if not Owners[gcxId] then
      err(msg, 'NOT_FOUND', 'Asset not registered: ' .. gcxId); return
    end
    if Frozen[gcxId] then
      err(msg, 'FROZEN', 'Asset is frozen: ' .. gcxId); return
    end
    if not isOwner(gcxId, msg.From) then
      err(msg, 'UNAUTHORIZED', 'Only the current owner can Amend'); return
    end

    local kind = optionalTag(msg, "Kind")
    if not kind or kind == '' then
      err(msg, 'MISSING_KIND', 'Amend requires Kind tag'); return
    end

    -- Payload arrives either as the message Data body (legacy) OR, for
    -- amendments carrying structured fields, as a Fields tag (the httpsig-safe
    -- path that avoids the multipart commitment desync). Prefer Data, fall back
    -- to the Fields tag. Additive + backward-compatible.
    local fields = nil
    local raw = (msg.Data and msg.Data ~= '') and msg.Data or optionalTag(msg, 'Fields')
    if raw and raw ~= '' then
      -- Fail CLOSED: if a payload was supplied but does not decode to a table,
      -- reject instead of silently storing fields={}. Otherwise a malformed
      -- Data body would suppress a valid Fields tag (and drop its correction
      -- txids) while the caller is told the amendment succeeded.
      local ok, decoded = pcall(json.decode, raw)
      if ok and type(decoded) == 'table' then
        fields = decoded
      else
        err(msg, 'BAD_FIELDS', 'Amend payload must be a JSON object')
        return
      end
    end

    -- Amend is the correction channel for bad inscription txids — a correction
    -- carrying a malformed arweave_tx/codex_tx would re-poison the record.
    -- Only these two keys are shape-checked; all other amendment fields pass
    -- through untouched. See isValidTxid for the Eval-gated deploy note.
    if fields then
      for _, k in ipairs({ 'arweave_tx', 'codex_tx' }) do
        if fields[k] ~= nil and not isValidTxid(fields[k]) then
          err(msg, 'INVALID_TXID', k .. ' must be 43 base64url chars [A-Za-z0-9_-]')
          return
        end
      end
    end

    Amendments[gcxId] = Amendments[gcxId] or {}
    local entry = {
      ts     = nowIso(msg),
      by     = msg.From,
      kind   = kind,
      fields = fields or {},
      note   = optionalTag(msg, "Note"),
    }
    table.insert(Amendments[gcxId], entry)

    reply(msg, 'Amend-Response', {
      asset_id        = gcxId,
      amendment_count = #Amendments[gcxId],
      kind            = kind,
      ts              = entry.ts,
    })
  end
)

Handlers.add('Amendments',
  Handlers.utils.hasMatchingTag('Action', 'Amendments'),
  function(msg)
    local gcxId = requireTag(msg, 'AssetId'); if not gcxId then return end
    reply(msg, 'Amendments-Response', {
      asset_id   = gcxId,
      amendments = Amendments[gcxId] or {},
      count      = Amendments[gcxId] and #Amendments[gcxId] or 0,
    })
  end
)

-- ---------------------------------------------------------------------------
-- Handlers: collections (career caps + read access)
-- ---------------------------------------------------------------------------

-- Authority-only: declare or update a collection's lifetime cap. The display
-- creator name is optional (e.g. SetCollectionCap Collection=vigor-genesis
-- Cap=1024 Creator="ViGOR"). The cap can be raised but not lowered below the
-- current count (which would put us in an inconsistent state).
Handlers.add('SetCollectionCap',
  Handlers.utils.hasMatchingTag('Action', 'SetCollectionCap'),
  function(msg)
    if not isAuthority(msg.From) then
      err(msg, 'UNAUTHORIZED', 'Only Authorities can SetCollectionCap'); return
    end
    local collection = requireTag(msg, 'Collection'); if not collection then return end
    local capStr     = requireTag(msg, 'Cap');        if not capStr then return end
    local cap = tonumber(capStr)
    if not cap or cap < 1 then
      err(msg, 'INVALID_CAP', 'Cap must be a positive integer'); return
    end
    local currentCount = CollectionCounts[collection] or 0
    if cap < currentCount then
      err(msg, 'CAP_BELOW_COUNT',
        'Cannot set cap to ' .. cap .. ' — collection already has ' .. currentCount .. ' registered')
      return
    end
    CollectionCaps[collection] = cap
    local creator = optionalTag(msg, 'Creator')
    if creator and creator ~= '' then CollectionCreator[collection] = creator end
    reply(msg, 'SetCollectionCap-Response', {
      collection = collection,
      cap        = cap,
      count      = currentCount,
      creator    = CollectionCreator[collection],
    })
  end
)

-- Public read: return the cap, current count, and remaining headroom for a
-- collection. Anyone can verify "X of Y registered" without trusting us.
Handlers.add('CollectionInfo',
  Handlers.utils.hasMatchingTag('Action', 'CollectionInfo'),
  function(msg)
    local collection = requireTag(msg, 'Collection'); if not collection then return end
    local cap = CollectionCaps[collection]
    local count = CollectionCounts[collection] or 0
    reply(msg, 'CollectionInfo-Response', {
      collection = collection,
      cap        = cap,
      count      = count,
      remaining  = cap and (cap - count) or nil,
      capped     = cap ~= nil,
      creator    = CollectionCreator[collection],
      complete   = cap ~= nil and count >= cap,
    })
  end
)

-- Public read: enumerate every collection the registry knows about.
Handlers.add('Collections',
  Handlers.utils.hasMatchingTag('Action', 'Collections'),
  function(msg)
    local list = {}
    for name, cap in pairs(CollectionCaps) do
      table.insert(list, {
        collection = name,
        cap        = cap,
        count      = CollectionCounts[name] or 0,
        creator    = CollectionCreator[name],
        complete   = (CollectionCounts[name] or 0) >= cap,
      })
    end
    reply(msg, 'Collections-Response', { collections = list, count = #list })
  end
)

-- ---------------------------------------------------------------------------
-- Handlers: governance
-- ---------------------------------------------------------------------------

Handlers.add('AddAuthority',
  Handlers.utils.hasMatchingTag('Action', 'AddAuthority'),
  function(msg)
    if not isAuthority(msg.From) then
      err(msg, 'UNAUTHORIZED', 'Only Authorities can AddAuthority'); return
    end
    local addr = requireTag(msg, 'Address'); if not addr then return end
    Authorities[addr] = true
    reply(msg, 'AddAuthority-Response', { added = addr, total = countKeys(Authorities) })
  end
)

Handlers.add('RemoveAuthority',
  Handlers.utils.hasMatchingTag('Action', 'RemoveAuthority'),
  function(msg)
    if not isAuthority(msg.From) then
      err(msg, 'UNAUTHORIZED', 'Only Authorities can RemoveAuthority'); return
    end
    local addr = requireTag(msg, 'Address'); if not addr then return end
    -- Don't allow removing the last authority; that would brick the registry.
    if Authorities[addr] and countKeys(Authorities) <= 1 then
      err(msg, 'LAST_AUTHORITY', 'Cannot remove the last Authority'); return
    end
    Authorities[addr] = nil
    reply(msg, 'RemoveAuthority-Response', { removed = addr, total = countKeys(Authorities) })
  end
)

Handlers.add('Freeze',
  Handlers.utils.hasMatchingTag('Action', 'Freeze'),
  function(msg)
    if not isAuthority(msg.From) then
      err(msg, 'UNAUTHORIZED', 'Only Authorities can Freeze'); return
    end
    local gcxId = requireTag(msg, 'AssetId'); if not gcxId then return end
    local reason = optionalTag(msg, 'Reason') or 'unspecified'
    Frozen[gcxId] = true
    -- Append-only audit: the *why* of a freeze (dmca / erroneous / owner_request)
    -- is itself permanent provenance, so a takedown leaves an immutable trail.
    Amendments[gcxId] = Amendments[gcxId] or {}
    table.insert(Amendments[gcxId], {
      ts     = nowIso(msg),
      by     = msg.From,
      kind   = 'freeze',
      fields = { reason = reason },
      note   = optionalTag(msg, 'Note'),
    })
    reply(msg, 'Freeze-Response', { asset_id = gcxId, frozen = true, reason = reason })
  end
)

Handlers.add('Unfreeze',
  Handlers.utils.hasMatchingTag('Action', 'Unfreeze'),
  function(msg)
    if not isAuthority(msg.From) then
      err(msg, 'UNAUTHORIZED', 'Only Authorities can Unfreeze'); return
    end
    local gcxId = requireTag(msg, 'AssetId'); if not gcxId then return end
    Frozen[gcxId] = nil
    Amendments[gcxId] = Amendments[gcxId] or {}
    table.insert(Amendments[gcxId], {
      ts     = nowIso(msg),
      by     = msg.From,
      kind   = 'unfreeze',
      fields = { reason = optionalTag(msg, 'Reason') or 'unspecified' },
      note   = optionalTag(msg, 'Note'),
    })
    reply(msg, 'Unfreeze-Response', { asset_id = gcxId, frozen = false })
  end
)

-- ---------------------------------------------------------------------------
-- Boot log (only fires once on first eval)
-- ---------------------------------------------------------------------------

if not Booted then
  Booted = true
  print('GCX-Registry-v1 booted. Owner: ' .. tostring(ao.env.Process.Owner))
  print('Schema: ' .. SchemaVersion)
  print('Authorities: ' .. tostring(countKeys(Authorities)))
end

-- One-time backfill of soulmark + phash inverted indexes from existing
-- Provenance. Runs once when the indexes are introduced so the dedup floor
-- works retroactively for assets registered before this patch landed.
-- IndexesBackfilled flag is independent of Booted.
if not IndexesBackfilled then
  IndexesBackfilled = true
  local marks, phashes = 0, 0
  for gcxId, prov in pairs(Provenance) do
    if prov.soulmark and SoulmarkToGcxId[prov.soulmark] == nil then
      SoulmarkToGcxId[prov.soulmark] = gcxId
      marks = marks + 1
    end
    if prov.phash and prov.phash ~= '' and PhashToGcxId[prov.phash] == nil then
      PhashToGcxId[prov.phash] = gcxId
      phashes = phashes + 1
    end
  end
  print('Indexes backfilled: ' .. marks .. ' soulmarks, ' .. phashes .. ' phashes')
end
