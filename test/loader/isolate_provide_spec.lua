-- Ported from cordis packages/loader/tests/isolate-provide.spec.ts (MIT, (c) Shigma)
local cordis = require("cordis")
local L = require("cordis.loader")
local T = require("loader.mock_loader")
local U = require("kit.util")

local FiberState = cordis.FiberState
local accessGlobal = L.accessGlobal

-- the slots of `name` in the service store: { key, description, impl, tag }
local function slots(ctx, name)
  local found = {}
  for key, impl in pairs(ctx.reflect.store) do
    if cordis.isSymbol(key) and impl and impl.name == name then
      found[#found + 1] = {
        key = key,
        description = key.description or "",
        impl = impl,
        tag = type(impl.value) == "table" and impl.value.tag or nil,
      }
    end
  end
  return found
end

local function find(list, predicate)
  for _, item in ipairs(list) do
    if predicate(item) then
      return item
    end
  end
end

local function some(list, predicate)
  return find(list, predicate) ~= nil
end

-- components: name -> function, or { fn, inject = ... } for a component
-- that carries `inject`
local function boot(components)
  local root, loader = T.setup()
  for name, component in pairs(components) do
    if type(component) == "table" then
      loader:mock(name, component[1]).inject = component.inject
    else
      loader:mock(name, component)
    end
  end
  return root, loader
end

local function started(loader, id)
  local entry = loader.store[id]
  local fiber = entry and entry.innerFiber
  expect(fiber).to.be.ok()
  fiber:await():await()
  return fiber
end

-- `setImmediate()`: one turn of the timer queue
local function setImmediate()
  T.sleep(0)
end

describe("Service Isolation: provide migration", function()
  -- isolate-provide.spec.ts:52
  it("keeps self access while the provision context changes realms", function()
    local reads = {}
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
        ctx:on("internal/update", function()
          table.insert(reads, ctx.svc.tag)
        end)
      end,
    })
    local id = loader:create({ name = "prov", config = { revision = 1 } }):await()
    local fiber = started(loader, id)
    loader:update(id, { isolate = { svc = "A" }, config = { revision = 2 } }):await()
    expect(reads).to.deep.equal({ "prov" })
    expect(fiber.ctx.svc.tag).to.equal("prov")
    cordis.await(root.fiber:dispose())
  end)

  -- isolate-provide.spec.ts:70
  it("reloads a self-provider after an isolate-only transfer", function()
    local calls = 0
    local duringReload
    local root, loader = boot({
      prov = function(ctx, config)
        calls = calls + 1
        if calls > 1 then
          duringReload = slots(ctx, "svc")
        end
        ctx:provide("svc", { tag = config and config.tag or "init" })
      end,
    })

    local id = loader:create({ name = "prov", config = { tag = "init" } }):await()
    started(loader, id)
    expect(calls).to.equal(1)
    local before = slots(root, "svc")
    expect(before).to.have.length(1)

    loader:update(id, { isolate = { svc = true } }):await()
    expect(calls).to.equal(1)
    local after = slots(root, "svc")
    expect(after).to.have.length(1)
    expect(after[1].impl).to.equal(before[1].impl)
    expect(after[1].key).never.to.equal(before[1].key)
    expect(root.reflect.store[before[1].key]).to.equal(nil)
    expect(after[1].description).to.equal("svc#" .. loader.store[id].options.id)

    loader:update(id, { config = { tag = "reloaded" } }):await()
    started(loader, id)
    expect(calls).to.equal(2)
    expect(duringReload).to.have.length(0)
    local reloaded = slots(root, "svc")
    expect(reloaded).to.have.length(1)
    expect(reloaded[1].impl).never.to.equal(before[1].impl)
    expect(reloaded[1].tag).to.equal("reloaded")
    expect(reloaded[1].description).to.equal(after[1].description)
  end)

  -- isolate-provide.spec.ts:107
  it("keeps an impl that reused the abandoned symbol", function()
    local calls = 0
    local root, loader = boot({
      prov = function(ctx)
        calls = calls + 1
        ctx:provide("svc", { tag = "prov" })
      end,
      other = function(ctx)
        ctx:provide("svc", { tag = "other" })
      end,
    })

    local id = loader:create({ name = "prov" }):await()
    started(loader, id)
    local before = slots(root, "svc")
    expect(before).to.have.length(1)

    loader:update(id, { isolate = { svc = true } }):await()
    expect(calls).to.equal(1)
    local moved = slots(root, "svc")
    expect(moved).to.have.length(1)
    expect(moved[1].impl).to.equal(before[1].impl)
    expect(moved[1].key).never.to.equal(before[1].key)
    expect(moved[1].description).to.equal("svc#" .. loader.store[id].options.id)
    expect(root.reflect.store[before[1].key]).to.equal(nil)

    local otherId = loader:create({ name = "other" }):await()
    started(loader, otherId)
    local other = find(slots(root, "svc"), function(slot)
      return slot.tag == "other"
    end)
    expect(other and other.key).to.equal(before[1].key)

    cordis.await(loader.store[id].innerFiber:dispose())
    local left = slots(root, "svc")
    expect(some(left, function(slot)
      return slot.impl == before[1].impl
    end)).to.equal(false)
    expect(some(left, function(slot)
      return slot.impl == other.impl
    end)).to.equal(true)
  end)

  -- isolate-provide.spec.ts:144
  it("retains a transferred provider until its consumers finish cleanup", function()
    local gate, open = cordis.Future.withResolvers(U.host())
    local timeline = {}
    local root, loader = boot({
      provider = function(ctx, config)
        ctx:provide("svc", { tag = config.tag })
        return function()
          table.insert(timeline, "closed: " .. config.tag)
        end
      end,
      consumer = {
        function(ctx)
          return cordis.async(function()
            gate:await()
            table.insert(timeline, "read: " .. ctx.svc.tag)
          end)
        end,
        inject = { "svc" },
      },
    })
    local id = loader:create({ name = "provider", config = { tag = "moved" } }):await()
    local provider = started(loader, id)
    local original = slots(root, "svc")[1]
    local uid = original.impl.uid
    loader:update(id, { isolate = { svc = "B" } }):await()
    local moved = slots(root, "svc")[1]
    expect(moved.impl).to.equal(original.impl)
    expect(moved.impl.uid).to.equal(uid)

    local otherId = loader:create({ name = "provider", config = { tag = "other" } }):await()
    started(loader, otherId)
    local other = find(slots(root, "svc"), function(slot)
      return slot.tag == "other"
    end)
    expect(other.key).to.equal(original.key)
    local consumerId = loader:create({ name = "consumer", isolate = { svc = "B" } }):await()
    started(loader, consumerId)

    local task = provider:dispose()
    setImmediate()
    local duringCleanup = table.move(timeline, 1, #timeline, 1, {})
    open()
    cordis.await(task)
    loader:await():await()
    expect(duringCleanup).to.deep.equal({})
    expect(timeline).to.deep.equal({ "read: moved", "closed: moved" })
    expect(root.reflect.store[moved.key]).to.equal(nil)
    expect(root.reflect.store[other.key]).to.equal(other.impl)
    expect(loader:expectFiber(consumerId).state).to.equal(FiberState.PENDING)
    cordis.await(root.fiber:dispose())
  end)

  -- isolate-provide.spec.ts:187
  it("keeps impls on intermediate symbols across repeated transfers", function()
    local calls = 0
    local root, loader = boot({
      prov = function(ctx)
        calls = calls + 1
        ctx:provide("svc", { tag = "prov" })
      end,
      rootUser = function(ctx)
        ctx:provide("svc", { tag = "rootUser" })
      end,
      keep = function() end,
      onA = function(ctx)
        ctx:provide("svc", { tag = "onA" })
      end,
    })

    local id = loader:create({ name = "prov" }):await()
    started(loader, id)
    local rootSlot = slots(root, "svc")[1]
    local original = rootSlot.impl

    loader:update(id, { isolate = { svc = "A" } }):await()
    expect(calls).to.equal(1)
    local atA = slots(root, "svc")
    expect(atA).to.have.length(1)
    expect(atA[1].impl).to.equal(original)
    expect(atA[1].key).to.equal(accessGlobal("svc", "A"))
    expect(root.reflect.store[rootSlot.key]).to.equal(nil)

    local rootUserId = loader:create({ name = "rootUser" }):await()
    started(loader, rootUserId)
    local rootUser = find(slots(root, "svc"), function(slot)
      return slot.tag == "rootUser"
    end)
    expect(rootUser and rootUser.key).to.equal(rootSlot.key)

    local keepId = loader:create({ name = "keep", isolate = { svc = "A" } }):await()
    started(loader, keepId)
    loader:update(id, { isolate = { svc = "B" } }):await()
    expect(calls).to.equal(1)
    local atB = find(slots(root, "svc"), function(slot)
      return slot.impl == original
    end)
    expect(atB and atB.key).to.equal(accessGlobal("svc", "B"))
    expect(root.reflect.store[atA[1].key]).to.equal(nil)

    local onAId = loader:create({ name = "onA", isolate = { svc = "A" } }):await()
    started(loader, onAId)
    local onA = find(slots(root, "svc"), function(slot)
      return slot.tag == "onA"
    end)
    expect(onA and onA.key).to.equal(atA[1].key)

    loader:update(id, { isolate = { svc = "C" } }):await()
    expect(calls).to.equal(1)
    local atC = find(slots(root, "svc"), function(slot)
      return slot.impl == original
    end)
    expect(atC and atC.key).to.equal(accessGlobal("svc", "C"))

    cordis.await(loader.store[id].innerFiber:dispose())
    local left = slots(root, "svc")
    expect(some(left, function(slot)
      return slot.impl == original
    end)).to.equal(false)
    expect(some(left, function(slot)
      return slot.impl == rootUser.impl
    end)).to.equal(true)
    expect(some(left, function(slot)
      return slot.impl == onA.impl
    end)).to.equal(true)
  end)

  -- isolate-provide.spec.ts:246
  it("does not delete another realm when one impl is transferred", function()
    local calls = 0
    local root, loader = boot({
      stay = function(ctx)
        ctx:provide("svc", { tag = "stay" })
      end,
      move = function(ctx)
        calls = calls + 1
        ctx:provide("svc", { tag = "move" })
      end,
    })

    local stayId = loader:create({ name = "stay", isolate = { svc = "stay" } }):await()
    local moveId = loader:create({ name = "move", isolate = { svc = "from" } }):await()
    started(loader, stayId)
    started(loader, moveId)
    local stay = find(slots(root, "svc"), function(slot)
      return slot.tag == "stay"
    end)
    local move = find(slots(root, "svc"), function(slot)
      return slot.tag == "move"
    end)
    expect(stay.key).to.equal(accessGlobal("svc", "stay"))
    expect(move.key).to.equal(accessGlobal("svc", "from"))

    loader:update(moveId, { isolate = { svc = "to" } }):await()
    expect(calls).to.equal(1)
    local moved = find(slots(root, "svc"), function(slot)
      return slot.impl == move.impl
    end)
    local stayAfter = find(slots(root, "svc"), function(slot)
      return slot.impl == stay.impl
    end)
    expect(moved and moved.key).to.equal(accessGlobal("svc", "to"))
    expect(moved and moved.key).never.to.equal(move.key)
    expect(stayAfter and stayAfter.key).to.equal(stay.key)

    cordis.await(loader.store[moveId].innerFiber:dispose())
    local left = slots(root, "svc")
    expect(some(left, function(slot)
      return slot.impl == stay.impl
    end)).to.equal(true)
    expect(some(left, function(slot)
      return slot.impl == move.impl
    end)).to.equal(false)
  end)

  -- isolate-provide.spec.ts:281 (rewritten: an `undefined` service value is recorded as `cordis.null`, as a list cannot hold nil)
  it("reports the service of each realm when a provider is transferred", function()
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
      end,
    })
    local id = loader:create({ name = "prov" }):await()
    started(loader, id)

    local outside, inside = {}, {}
    local function tagOf(value)
      return type(value) == "table" and value.tag or cordis.null
    end
    root:on("internal/service", function(_, name, value)
      if name == "svc" then
        table.insert(outside, tagOf(value))
      end
    end)
    root:isolate("svc", accessGlobal("svc", "A")):on("internal/service", function(_, name, value)
      if name == "svc" then
        table.insert(inside, tagOf(value))
      end
    end)
    loader:update(id, { isolate = { svc = "A" } }):await()
    expect(root:get("svc")).to.equal(nil)
    expect(outside).to.deep.equal({ cordis.null })
    expect(inside).to.deep.equal({ "prov" })
  end)

  -- isolate-provide.spec.ts:304
  it("keeps a provider pinned by an isolated context when its entry is transferred", function()
    local inner
    local consumer = {
      inject = { "svc" },
      apply = function(ctx)
        inner = ctx.fiber
      end,
    }
    local root, loader = boot({
      prov = function(ctx)
        local pinned = ctx:isolate("svc", accessGlobal("svc", "A"))
        pinned:provide("svc", { tag = "pinned" })
        pinned:plugin(consumer)
      end,
      outer = { function() end, inject = { "svc" } },
    })

    local id = loader:create({ name = "prov", isolate = { svc = "A" } }):await()
    started(loader, id)
    local outerId = loader:create({ name = "outer", isolate = { svc = "B" } }):await()
    inner:await():await()
    expect(inner.state).to.equal(FiberState.ACTIVE)

    loader:update(id, { isolate = { svc = "B" } }):await()
    loader:await():await()
    local pinned = root.reflect.store[accessGlobal("svc", "A")]
    expect(pinned and pinned.value.tag).to.equal("pinned")
    expect(root.reflect.store[accessGlobal("svc", "B")]).to.equal(nil)
    expect(inner.state).to.equal(FiberState.ACTIVE)
    expect(loader:expectFiber(outerId).state).to.equal(FiberState.PENDING)
  end)

  -- isolate-provide.spec.ts:332 (rewritten: an `undefined` service value is recorded as `cordis.null`, as a list cannot hold nil)
  local function notifies(mode)
    return function()
      local gate, open = cordis.Future.withResolvers(U.host())
      local disposers, consumers = {}, {}
      local starts, stops = {}, {}
      local root, loader = boot({
        provider = function(ctx, config)
          disposers[config.tag] = ctx:provide("svc", { tag = config.tag })
        end,
        consumer = {
          function(ctx, config)
            consumers[config.tag] = ctx
            table.insert(starts, ctx.svc.tag)
            return cordis.async(function()
              gate:await()
              table.insert(stops, ctx.svc.tag)
            end)
          end,
          inject = { "svc" },
        },
      })
      local first = loader:create({ name = "provider", config = { tag = "first" }, isolate = { svc = "A" } }):await()
      local second = loader:create({ name = "provider", config = { tag = "second" }, isolate = { svc = "B" } }):await()
      local ca = loader:create({ name = "consumer", config = { tag = "A" }, isolate = { svc = "A" } }):await()
      local cb = loader:create({ name = "consumer", config = { tag = "B" }, isolate = { svc = "B" } }):await()
      for _, id in ipairs({ first, second, ca, cb }) do
        started(loader, id)
      end
      local a = find(slots(root, "svc"), function(slot)
        return slot.tag == "first"
      end)
      local b = find(slots(root, "svc"), function(slot)
        return slot.tag == "second"
      end)

      loader:update(first, { isolate = { svc = "B" } }):await()
      expect(root.reflect.store[a.key]).to.equal(a.impl)
      expect(root.reflect.store[b.key]).to.equal(b.impl)
      expect(loader:expectFiber(first).ctx.svc.tag).to.equal("first")
      expect(starts).to.deep.equal({ "first", "second" })
      expect(stops).to.deep.equal({})

      local eventsA, eventsB = {}, {}
      local function tagOf(value)
        return type(value) == "table" and value.tag or cordis.null
      end
      root:isolate("svc", a.key):on("internal/service", function(_, name, value)
        if name == "svc" then
          table.insert(eventsA, tagOf(value))
        end
      end)
      root:isolate("svc", b.key):on("internal/service", function(_, name, value)
        if name == "svc" then
          table.insert(eventsB, tagOf(value))
        end
      end)
      local completed = false
      local result
      if mode == "fiber" then
        result = loader:expectFiber(first):dispose()
      else
        result = disposers.first()
      end
      local task = cordis.Future.resolve(U.host(), result):next(function()
        completed = true
      end)
      setImmediate()
      local completedDuringCleanup = completed
      open()
      task:await()
      loader:await():await()
      expect(completedDuringCleanup).to.equal(false)
      expect(stops).to.deep.equal({ "first" })
      expect(loader:expectFiber(ca).state).to.equal(FiberState.PENDING)
      expect(function()
        return consumers.A.svc
      end).to.throw("inactive context")
      expect(loader:expectFiber(cb).state).to.equal(FiberState.ACTIVE)
      expect(consumers.B.svc.tag).to.equal("second")
      expect(root.reflect.store[a.key]).to.equal(nil)
      expect(root.reflect.store[b.key]).to.equal(b.impl)
      expect(eventsA).to.deep.equal(mode == "fiber" and { "first", cordis.null } or { cordis.null })
      expect(eventsB).to.deep.equal({})

      local replacement =
        loader:create({ name = "provider", config = { tag = "replacement" }, isolate = { svc = "A" } }):await()
      started(loader, replacement)
      loader:await():await()
      expect(loader:expectFiber(ca).state).to.equal(FiberState.ACTIVE)
      expect(consumers.A.svc.tag).to.equal("replacement")
      expect(starts).to.deep.equal({ "first", "second", "replacement" })
      expect(stops).to.deep.equal({ "first" })
      expect(loader:expectFiber(cb).state).to.equal(FiberState.ACTIVE)
      expect(consumers.B.svc.tag).to.equal("second")
      expect(eventsB).to.deep.equal({})
    end
  end
  it("notifies the retained realm on fiber disposal after a blocked transfer", notifies("fiber"))
  it("notifies the retained realm on provide disposal after a blocked transfer", notifies("provide"))

  it("keeps store and notifications consistent across overlapping isolate updates", function()
    local gate, open = cordis.Future.withResolvers(U.host())
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
        ctx:on("internal/update", function(_, cfg)
          if cfg and cfg.wait then
            return gate
          end
        end)
      end,
      consumer = { function() end, inject = { "svc" } },
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" }, config = { wait = false } }):await()
    local original = started(loader, provId)
    local cA = loader:create({ name = "consumer", isolate = { svc = "A" } }):await()
    local cB = loader:create({ name = "consumer", isolate = { svc = "B" } }):await()
    local cC = loader:create({ name = "consumer", isolate = { svc = "C" } }):await()
    started(loader, cA)
    loader:await():await()

    local impl = root.reflect.store[accessGlobal("svc", "A")]
    expect(impl).to.be.ok()

    -- Overlapping async update followed immediately by another isolate update
    local t1 = loader:update(provId, { isolate = { svc = "B" }, config = { wait = true } })
    local t2 = loader:update(provId, { isolate = { svc = "C" } })
    open()
    t1:await()
    t2:await()
    loader:await():await()

    expect(root.reflect.store[accessGlobal("svc", "A")]).to.equal(nil)
    expect(root.reflect.store[accessGlobal("svc", "B")]).to.equal(nil)
    expect(root.reflect.store[accessGlobal("svc", "C")]).to.equal(impl)
    expect(impl.isolate).to.equal(accessGlobal("svc", "C"))
    expect(original.ctx.svc.tag).to.equal("prov")
    expect(loader:expectFiber(cA).state).to.equal(FiberState.PENDING)
    expect(loader:expectFiber(cB).state).to.equal(FiberState.PENDING)
    expect(loader:expectFiber(cC).state).to.equal(FiberState.ACTIVE)

    -- Back-to-back isolate-only updates without awaiting between calls
    loader:update(provId, { isolate = { svc = "A" } })
    loader:update(provId, { isolate = { svc = "B" } })
    loader:await():await()

    expect(root.reflect.store[accessGlobal("svc", "A")]).to.equal(nil)
    expect(root.reflect.store[accessGlobal("svc", "C")]).to.equal(nil)
    expect(root.reflect.store[accessGlobal("svc", "B")]).to.equal(impl)
    expect(impl.isolate).to.equal(accessGlobal("svc", "B"))
    expect(loader:expectFiber(cA).state).to.equal(FiberState.PENDING)
    expect(loader:expectFiber(cB).state).to.equal(FiberState.ACTIVE)
    expect(loader:expectFiber(cC).state).to.equal(FiberState.PENDING)
    cordis.await(root.fiber:dispose())
  end)

  it("handles re-entrant isolate updates during reconciliation without deadlock or lost impl", function()
    local root, loader
    local provId
    root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
        ctx:on("internal/update", function(_, cfg)
          if cfg and cfg.reenter then
            loader:update(provId, { isolate = { svc = "C" } }):await()
          end
        end)
      end,
      consumer = { function() end, inject = { "svc" } },
    })

    provId = loader:create({ name = "prov", isolate = { svc = "A" }, config = { reenter = false } }):await()
    started(loader, provId)
    local cA = loader:create({ name = "consumer", isolate = { svc = "A" } }):await()
    local cC = loader:create({ name = "consumer", isolate = { svc = "C" } }):await()
    started(loader, cA)
    loader:await():await()

    local impl = root.reflect.store[accessGlobal("svc", "A")]
    expect(impl).to.be.ok()

    loader:update(provId, { isolate = { svc = "B" }, config = { reenter = true } }):await()
    loader:await():await()

    expect(root.reflect.store[accessGlobal("svc", "A")]).to.equal(nil)
    expect(root.reflect.store[accessGlobal("svc", "B")]).to.equal(nil)
    expect(root.reflect.store[accessGlobal("svc", "C")]).to.equal(impl)
    expect(impl.isolate).to.equal(accessGlobal("svc", "C"))
    expect(loader:expectFiber(cA).state).to.equal(FiberState.PENDING)
    expect(loader:expectFiber(cC).state).to.equal(FiberState.ACTIVE)
    cordis.await(root.fiber:dispose())
  end)

  it("keeps isolate map, store, and notifications consistent when reconciliation fails", function()
    local Config = {
      ["~standard"] = {
        version = 1,
        vendor = "test",
        validate = function(value)
          if value and value.ok then
            return { value = value }
          end
          return { issues = { { message = "not ok" } } }
        end,
      },
    }
    local root, loader = boot({
      consumer = { function() end, inject = { "svc" } },
    })
    loader.modules.prov = {
      name = "prov",
      Config = Config,
      apply = function(ctx)
        ctx:provide("svc", { tag = "prov" })
      end,
    }

    local provId = loader:create({ name = "prov", isolate = { svc = "A" }, config = { ok = true } }):await()
    started(loader, provId)
    local cA = loader:create({ name = "consumer", isolate = { svc = "A" } }):await()
    local cB = loader:create({ name = "consumer", isolate = { svc = "B" } }):await()
    started(loader, cA)
    loader:await():await()

    local impl = root.reflect.store[accessGlobal("svc", "A")]
    expect(impl).to.be.ok()

    expect(loader:update(provId, { isolate = { svc = "B" }, config = { ok = false } })).to.reject("invalid config")
    loader:await():await()

    expect(loader.store[provId].ctx[cordis.Context.isolate].svc).to.equal(accessGlobal("svc", "B"))
    expect(root.reflect.store[accessGlobal("svc", "A")]).to.equal(nil)
    expect(root.reflect.store[accessGlobal("svc", "B")]).to.equal(impl)
    expect(impl.isolate).to.equal(accessGlobal("svc", "B"))
    expect(loader:expectFiber(provId).ctx:get("svc").tag).to.equal("prov")
    expect(loader:expectFiber(cA).state).to.equal(FiberState.PENDING)
    expect(loader:expectFiber(cB).state).to.equal(FiberState.ACTIVE)
    cordis.await(root.fiber:dispose())
  end)

  it("handles a re-entrant isolate update triggered by an internal/service listener during flush", function()
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
      end,
      consumer = { function() end, inject = { "svc" } },
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" } }):await()
    started(loader, provId)
    local cA = loader:create({ name = "consumer", isolate = { svc = "A" } }):await()
    local cB = loader:create({ name = "consumer", isolate = { svc = "B" } }):await()
    local cC = loader:create({ name = "consumer", isolate = { svc = "C" } }):await()
    started(loader, cA)
    loader:await():await()

    local impl = root.reflect.store[accessGlobal("svc", "A")]
    expect(impl).to.be.ok()

    local triggered = false
    local off
    off = root:isolate("svc", accessGlobal("svc", "A")):on("internal/service", function(_, name)
      if name == "svc" and not triggered then
        triggered = true
        off()
        loader:update(provId, { isolate = { svc = "C" } })
      end
    end)

    loader:update(provId, { isolate = { svc = "B" } }):await()
    loader:await():await()

    expect(triggered).to.equal(true)
    expect(root.reflect.store[accessGlobal("svc", "A")]).to.equal(nil)
    expect(root.reflect.store[accessGlobal("svc", "B")]).to.equal(nil)
    expect(root.reflect.store[accessGlobal("svc", "C")]).to.equal(impl)
    expect(impl.isolate).to.equal(accessGlobal("svc", "C"))
    expect(loader:expectFiber(cA).state).to.equal(FiberState.PENDING)
    expect(loader:expectFiber(cB).state).to.equal(FiberState.PENDING)
    expect(loader:expectFiber(cC).state).to.equal(FiberState.ACTIVE)
    cordis.await(root.fiber:dispose())
  end)

  it("does not migrate a newly registered provision when entry is disposed while reconciliation is pending", function()
    local gates = {}
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "first" })
        ctx:on("internal/update", function(_, cfg)
          if cfg and cfg.gateKey then
            local g, resolve, reject = cordis.Future.withResolvers(U.host())
            gates[cfg.gateKey] = { resolve = resolve, reject = reject }
            return g
          end
        end)
      end,
      other = function(ctx)
        ctx:provide("svc", { tag = "other" })
      end,
    })

    -- Resolve path after entry disposal
    local prov1 = loader:create({ name = "prov", isolate = { svc = "A" }, config = {} }):await()
    started(loader, prov1)
    local t1 = loader:update(prov1, { isolate = { svc = "B" }, config = { gateKey = "resolvePath" } })
    loader:remove(prov1)
    local other1 = loader:create({ name = "other", isolate = { svc = "A" } }):await()
    started(loader, other1)
    local implOther1 = root.reflect.store[accessGlobal("svc", "A")]
    expect(implOther1).to.be.ok()
    expect(implOther1.value.tag).to.equal("other")

    gates.resolvePath.resolve()
    t1:await()
    loader:await():await()

    expect(root.reflect.store[accessGlobal("svc", "A")]).to.equal(implOther1)
    expect(root.reflect.store[accessGlobal("svc", "B")]).to.equal(nil)
    expect(implOther1.isolate).to.equal(accessGlobal("svc", "A"))

    -- Reject path after entry disposal
    local prov2 = loader:create({ name = "prov", isolate = { svc = "C" }, config = {} }):await()
    started(loader, prov2)
    local t2 = loader:update(prov2, { isolate = { svc = "D" }, config = { gateKey = "rejectPath" } })
    loader:remove(prov2)
    local other2 = loader:create({ name = "other", isolate = { svc = "C" } }):await()
    started(loader, other2)
    local implOther2 = root.reflect.store[accessGlobal("svc", "C")]
    expect(implOther2).to.be.ok()
    expect(implOther2.value.tag).to.equal("other")

    gates.rejectPath.reject(cordis.Error.new("reconcile aborted"))
    expect(t2).to.reject("reconcile aborted")
    loader:await():await()

    expect(root.reflect.store[accessGlobal("svc", "C")]).to.equal(implOther2)
    expect(root.reflect.store[accessGlobal("svc", "D")]).to.equal(nil)
    expect(implOther2.isolate).to.equal(accessGlobal("svc", "C"))
    cordis.await(root.fiber:dispose())
  end)

  it("notifies target realm and surfaces error when source realm internal/service listener throws", function()
    local Config = {
      ["~standard"] = {
        version = 1,
        vendor = "test",
        validate = function(value)
          if value and value.ok then
            return { value = value }
          end
          return { issues = { { message = "not ok" } } }
        end,
      },
    }
    local root, loader = boot({
      consumer = { function() end, inject = { "svc" } },
    })
    loader.modules.prov = {
      name = "prov",
      Config = Config,
      apply = function(ctx)
        ctx:provide("svc", { tag = "prov" })
      end,
    }

    local provId = loader:create({ name = "prov", isolate = { svc = "A" }, config = { ok = true } }):await()
    started(loader, provId)
    local cA = loader:create({ name = "consumer", isolate = { svc = "A" } }):await()
    local cB = loader:create({ name = "consumer", isolate = { svc = "B" } }):await()
    local cC = loader:create({ name = "consumer", isolate = { svc = "C" } }):await()
    started(loader, cA)
    loader:await():await()

    local impl = root.reflect.store[accessGlobal("svc", "A")]
    expect(impl).to.be.ok()

    local offA = root:isolate("svc", accessGlobal("svc", "A")):on("internal/service", function(_, name)
      if name == "svc" then
        error(cordis.Error.new("realm A listener boom"))
      end
    end)

    local task1 = loader:update(provId, { isolate = { svc = "B" } })
    expect(task1).to.reject("realm A listener boom")
    loader:await():await()
    offA()

    expect(root.reflect.store[accessGlobal("svc", "A")]).to.equal(nil)
    expect(root.reflect.store[accessGlobal("svc", "B")]).to.equal(impl)
    expect(impl.isolate).to.equal(accessGlobal("svc", "B"))
    expect(loader:expectFiber(cA).state).to.equal(FiberState.PENDING)
    expect(loader:expectFiber(cB).state).to.equal(FiberState.ACTIVE)

    local offB = root:isolate("svc", accessGlobal("svc", "B")):on("internal/service", function(_, name)
      if name == "svc" then
        error(cordis.Error.new("realm B listener boom"))
      end
    end)

    local caught
    loader
      :update(provId, { isolate = { svc = "C" }, config = { ok = false } })
      :catch(function(err)
        caught = err
      end)
      :await()
    offB()

    expect(caught).to.be.instanceof(cordis.AggregateError)
    expect(caught.errors).to.have.length(2)
    expect(loader:expectFiber(cB).state).to.equal(FiberState.PENDING)
    expect(loader:expectFiber(cC).state).to.equal(FiberState.ACTIVE)
    cordis.await(root.fiber:dispose())
  end)

  it("does not re-reconcile superseded config on re-entrant isolate and config update from internal/service", function()
    local seenConfigs = {}
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
        ctx:on("internal/update", function(_, cfg)
          table.insert(seenConfigs, cfg.n)
        end)
      end,
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" }, config = { n = 0 } }):await()
    started(loader, provId)

    local triggered = false
    local off
    off = root:isolate("svc", accessGlobal("svc", "A")):on("internal/service", function(_, name)
      if name == "svc" and not triggered then
        triggered = true
        off()
        loader:update(provId, { isolate = { svc = "C" }, config = { n = 2 } })
      end
    end)

    loader:update(provId, { isolate = { svc = "B" }, config = { n = 1 } }):await()
    loader:await():await()

    expect(seenConfigs).to.deep.equal({ 1, 2 })
    expect(root.reflect.store[accessGlobal("svc", "C")]).to.be.ok()
    expect(root.reflect.store[accessGlobal("svc", "A")]).to.equal(nil)
    expect(root.reflect.store[accessGlobal("svc", "B")]).to.equal(nil)
    cordis.await(root.fiber:dispose())
  end)

  it(
    "delivers notifications in final-consistent order when an earlier target listener triggers another migration",
    function()
      local root, loader = boot({
        prov = function(ctx)
          ctx:provide("svc", { tag = "prov" })
        end,
      })

      local provId = loader:create({ name = "prov", isolate = { svc = "A" } }):await()
      started(loader, provId)
      local impl = root.reflect.store[accessGlobal("svc", "A")]
      expect(impl).to.be.ok()

      local realmB = root:isolate("svc", accessGlobal("svc", "B"))
      local triggered = false
      local off1
      off1 = realmB:on("internal/service", function(_, name)
        if name == "svc" and not triggered then
          triggered = true
          off1()
          loader:update(provId, { isolate = { svc = "C" } })
        end
      end)

      local listener2Events = {}
      realmB:on("internal/service", function(_, name, value)
        if name == "svc" then
          table.insert(listener2Events, type(value) == "table" and value.tag or cordis.null)
        end
      end)

      loader:update(provId, { isolate = { svc = "B" } }):await()
      loader:await():await()

      expect(listener2Events).to.deep.equal({ "prov", cordis.null })
      expect(root.reflect.store[accessGlobal("svc", "B")]).to.equal(nil)
      expect(root.reflect.store[accessGlobal("svc", "C")]).to.equal(impl)
      cordis.await(root.fiber:dispose())
    end
  )

  it("preserves nil-reason rejections via cordis.null when aggregating isolate patch errors", function()
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc1", { tag = "prov1" })
        ctx:provide("svc2", { tag = "prov2" })
        ctx:on("internal/update", function()
          return cordis.Future.reject(U.host(), nil)
        end)
      end,
    })

    local provId = loader:create({ name = "prov", isolate = { svc1 = "A", svc2 = "A" }, config = { n = 1 } }):await()
    started(loader, provId)

    local realmA = root:isolate("svc1", accessGlobal("svc1", "A")):isolate("svc2", accessGlobal("svc2", "A"))
    local obsErr = cordis.Error.new("obs1")
    realmA:on("internal/service", function(_, name)
      if name == "svc1" then
        error(obsErr)
      elseif name == "svc2" then
        error(nil)
      end
    end)

    local caught
    loader
      :update(provId, { isolate = { svc1 = "B", svc2 = "B" }, config = { n = 2 } })
      :catch(function(err)
        caught = err
      end)
      :await()

    expect(caught).to.be.instanceof(cordis.AggregateError)
    expect(caught.errors).to.have.length(2)
    expect(caught.errors[1]).to.be.instanceof(cordis.AggregateError)
    expect(caught.errors[1].errors).to.have.length(2)
    expect(caught.errors[1].errors[1]).to.equal(obsErr)
    expect(caught.errors[1].errors[2]).to.equal("<no error object>")
    expect(caught.errors[2]).to.equal(cordis.null)
    cordis.await(root.fiber:dispose())
  end)

  it("applies each queued isolate snapshot in order when a listener triggers multiple migrations", function()
    local seenConfigs = {}
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
        ctx:on("internal/update", function(_, cfg)
          table.insert(seenConfigs, cfg.n)
        end)
      end,
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" }, config = { n = 0 } }):await()
    started(loader, provId)
    local impl = root.reflect.store[accessGlobal("svc", "A")]

    local eventsC, eventsD = {}, {}
    local function tagOf(value)
      return type(value) == "table" and value.tag or cordis.null
    end
    root:isolate("svc", accessGlobal("svc", "C")):on("internal/service", function(_, name, value)
      if name == "svc" then
        table.insert(eventsC, tagOf(value))
      end
    end)
    root:isolate("svc", accessGlobal("svc", "D")):on("internal/service", function(_, name, value)
      if name == "svc" then
        table.insert(eventsD, tagOf(value))
      end
    end)

    local triggered = false
    local offB
    offB = root:isolate("svc", accessGlobal("svc", "B")):on("internal/service", function(_, name)
      if name == "svc" and not triggered then
        triggered = true
        offB()
        loader:update(provId, { isolate = { svc = "C" }, config = { n = 2 } })
        loader:update(provId, { isolate = { svc = "D" }, config = { n = 3 } })
      end
    end)

    loader:update(provId, { isolate = { svc = "B" }, config = { n = 1 } }):await()
    loader:await():await()

    expect(eventsC).to.deep.equal({ "prov", cordis.null })
    expect(eventsD).to.deep.equal({ "prov" })
    expect(seenConfigs).to.deep.equal({ 1, 2, 3 })
    expect(root.reflect.store[accessGlobal("svc", "D")]).to.equal(impl)
    cordis.await(root.fiber:dispose())
  end)

  it("does not let re-entrant updates inside internal/update preempt earlier queued updates", function()
    local seenConfigs = {}
    local root, loader
    local provId
    root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
        ctx:on("internal/update", function(_, cfg)
          table.insert(seenConfigs, cfg.n)
          if cfg.n == 1 then
            loader:update(provId, { isolate = { svc = "D" }, config = { n = 3 } })
          end
        end)
      end,
    })

    provId = loader:create({ name = "prov", isolate = { svc = "A" }, config = { n = 0 } }):await()
    started(loader, provId)

    local triggered = false
    local offA
    offA = root:isolate("svc", accessGlobal("svc", "A")):on("internal/service", function(_, name)
      if name == "svc" and not triggered then
        triggered = true
        offA()
        loader:update(provId, { isolate = { svc = "C" }, config = { n = 2 } })
      end
    end)

    loader:update(provId, { isolate = { svc = "B" }, config = { n = 1 } }):await()
    loader:await():await()

    expect(seenConfigs).to.deep.equal({ 1, 2, 3 })
    expect(loader:expectFiber(provId).config.n).to.equal(3)
    expect(loader.store[provId].options.config.n).to.equal(3)
    expect(root.reflect.store[accessGlobal("svc", "D")]).to.be.ok()
    cordis.await(root.fiber:dispose())
  end)

  it("does not let re-entrant updates during drain preempt remaining queued updates", function()
    local seenConfigs = {}
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
        ctx:on("internal/update", function(_, cfg)
          table.insert(seenConfigs, cfg.n)
        end)
      end,
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" }, config = { n = 0 } }):await()
    started(loader, provId)

    local triggeredA = false
    local offA
    offA = root:isolate("svc", accessGlobal("svc", "A")):on("internal/service", function(_, name)
      if name == "svc" and not triggeredA then
        triggeredA = true
        offA()
        loader:update(provId, { isolate = { svc = "C" }, config = { n = 2 } })
        loader:update(provId, { isolate = { svc = "D" }, config = { n = 3 } })
      end
    end)

    local triggeredC = false
    local offC
    offC = root:isolate("svc", accessGlobal("svc", "C")):on("internal/service", function(_, name)
      if name == "svc" and not triggeredC then
        triggeredC = true
        offC()
        loader:update(provId, { isolate = { svc = "E" }, config = { n = 4 } })
      end
    end)

    loader:update(provId, { isolate = { svc = "B" }, config = { n = 1 } }):await()
    loader:await():await()

    expect(seenConfigs).to.deep.equal({ 1, 2, 3, 4 })
    expect(loader:expectFiber(provId).config.n).to.equal(4)
    expect(loader.store[provId].options.config.n).to.equal(4)
    expect(root.reflect.store[accessGlobal("svc", "E")]).to.be.ok()
    cordis.await(root.fiber:dispose())
  end)

  it("resets patching state and settles all queued futures when notifier lookup throws synchronously", function()
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
      end,
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" } }):await()
    started(loader, provId)
    local entry = loader.store[provId]

    local queuedTask
    local origIsolate = entry.ctx.isolate
    local calls = 0
    local offA
    offA = root:isolate("svc", accessGlobal("svc", "A")):on("internal/service", function(_, name)
      if name == "svc" then
        offA()
        queuedTask = loader:update(provId, { isolate = { svc = "C" } })
        -- Inject synchronous failure on outer side=2 notifier:isolate lookup
        cordis.proto.defineOwn(entry.ctx, "isolate", function(...)
          calls = calls + 1
          if calls == 1 then
            error(cordis.Error.new("notifier isolate boom"))
          end
          return origIsolate(...)
        end)
      end
    end)

    local outerTask = loader:update(provId, { isolate = { svc = "B" } })
    expect(outerTask).to.reject("notifier isolate boom")
    cordis.proto.delete(entry.ctx, "isolate")
    queuedTask:await()
    loader:await():await()

    expect(not entry._patching).to.equal(true)
    expect(entry._patchQueue).to.equal(nil)
    expect(root.reflect.store[accessGlobal("svc", "C")]).to.be.ok()

    -- Subsequent updates continue to work normally
    loader:update(provId, { isolate = { svc = "D" } }):await()
    expect(root.reflect.store[accessGlobal("svc", "D")]).to.be.ok()
    cordis.await(root.fiber:dispose())
  end)

  it("handles awaiting a re-entrant isolate update inside internal/service without deadlocking", function()
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
      end,
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" } }):await()
    started(loader, provId)

    local triggered = false
    local offB
    offB = root:isolate("svc", accessGlobal("svc", "B")):on("internal/service", function(_, name)
      if name == "svc" and not triggered then
        triggered = true
        offB()
        loader:update(provId, { isolate = { svc = "C" } }):await()
      end
    end)

    local task = loader:update(provId, { isolate = { svc = "B" } })
    expect(task).to.reject("cannot await a re-entrant isolate update while notifying")
    loader:await():await()

    -- Move back to A, then test spawned cordis.async awaiting a re-entrant update from internal/service
    loader:update(provId, { isolate = { svc = "A" } }):await()
    local asyncTask
    local triggeredAsync = false
    local offB2
    offB2 = root:isolate("svc", accessGlobal("svc", "B")):on("internal/service", function(_, name)
      if name == "svc" and not triggeredAsync then
        triggeredAsync = true
        offB2()
        asyncTask = cordis.async(function()
          loader:update(provId, { isolate = { svc = "D" } }):await()
        end)()
      end
    end)

    loader:update(provId, { isolate = { svc = "B" } }):await()
    asyncTask:await()
    loader:await():await()
    expect(root.reflect.store[accessGlobal("svc", "D")]).to.be.ok()
    cordis.await(root.fiber:dispose())
  end)

  it("preserves false and deleted (nil) config snapshots across re-entrant isolate updates", function()
    local seenConfigs = {}
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
        ctx:on("internal/update", function(_, cfg)
          table.insert(seenConfigs, cfg == nil and cordis.null or cfg)
        end)
      end,
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" }, config = { n = 1 } }):await()
    started(loader, provId)

    -- Test `config = false` snapshot
    local triggeredFalse = false
    local offA
    offA = root:isolate("svc", accessGlobal("svc", "A")):on("internal/service", function(_, name)
      if name == "svc" and not triggeredFalse then
        triggeredFalse = true
        offA()
        loader:update(provId, { isolate = { svc = "C" }, config = { n = 2 } })
      end
    end)

    loader:update(provId, { isolate = { svc = "B" }, config = false }):await()
    loader:await():await()
    expect(seenConfigs).to.deep.equal({ false, { n = 2 } })

    -- Test deleted (`config = cordis.null` -> nil) snapshot
    seenConfigs = {}
    local triggeredNil = false
    local offC
    offC = root:isolate("svc", accessGlobal("svc", "C")):on("internal/service", function(_, name)
      if name == "svc" and not triggeredNil then
        triggeredNil = true
        offC()
        loader:update(provId, { isolate = { svc = "E" }, config = { n = 3 } })
      end
    end)

    loader:update(provId, { isolate = { svc = "D" }, config = cordis.null }):await()
    loader:await():await()
    expect(seenConfigs).to.deep.equal({ cordis.null, { n = 3 } })
    cordis.await(root.fiber:dispose())
  end)

  it("drains requests enqueued while processing the last remaining queued item", function()
    local seenConfigs = {}
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
        ctx:on("internal/update", function(_, cfg)
          table.insert(seenConfigs, cfg.n)
        end)
      end,
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" }, config = { n = 0 } }):await()
    started(loader, provId)
    local impl = root.reflect.store[accessGlobal("svc", "A")]

    local t2, t3
    local offB
    offB = root:isolate("svc", accessGlobal("svc", "B")):on("internal/service", function(_, name)
      if name == "svc" then
        offB()
        t2 = loader:update(provId, { isolate = { svc = "C" }, config = { n = 2 } })
      end
    end)

    local offC
    offC = root:isolate("svc", accessGlobal("svc", "C")):on("internal/service", function(_, name)
      if name == "svc" then
        offC()
        t3 = loader:update(provId, { isolate = { svc = "D" }, config = { n = 3 } })
      end
    end)

    local t1 = loader:update(provId, { isolate = { svc = "B" }, config = { n = 1 } })
    t1:await()
    t2:await()
    t3:await()
    loader:await():await()

    expect(t1:state()).to.equal("fulfilled")
    expect(t2:state()).to.equal("fulfilled")
    expect(t3:state()).to.equal("fulfilled")
    expect(seenConfigs).to.deep.equal({ 1, 2, 3 })
    expect(loader.store[provId].options.isolate.svc).to.equal("D")
    expect(loader:expectFiber(provId).config.n).to.equal(3)
    expect(root.reflect.store[accessGlobal("svc", "D")]).to.equal(impl)
    cordis.await(root.fiber:dispose())
  end)

  it("rejects re-entrant derived combinators, late adoption, and cross-task wait cycles without deadlocking", function()
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
      end,
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" } }):await()
    started(loader, provId)

    local function checkCycleAwait(waitKind, buildAndAwait)
      loader:update(provId, { isolate = { svc = "A" } }):await()
      local queued
      local errFromAwait
      local offB
      offB = root:isolate("svc", accessGlobal("svc", "B")):on("internal/service", function(_, name)
        if name == "svc" then
          offB()
          local ok, err = pcall(function()
            buildAndAwait(function()
              queued = loader:update(provId, { isolate = { svc = "C" } })
              return queued
            end)
          end)
          expect(ok).to.equal(false)
          errFromAwait = err
          error(err, 0)
        end
      end)

      local outer = loader:update(provId, { isolate = { svc = "B" } })
      expect(outer).to.reject("cannot await")
      expect(errFromAwait).to.be.ok()
      if queued then
        queued:await()
      end
      loader:await():await()
      expect(root.reflect.store[accessGlobal("svc", "C")]).to.be.ok()
    end

    checkCycleAwait("finally", function(make)
      return make():finally(function() end):await()
    end)

    checkCycleAwait("all", function(make)
      return cordis.Future.all(U.host(), { make() }):await()
    end)

    checkCycleAwait("allSettled", function(make)
      return cordis.Future.allSettled(U.host(), { make() }):await()
    end)

    checkCycleAwait("lateAdoption", function(make)
      return cordis.Future
        .resolve(U.host(), nil)
        :next(function()
          return make()
        end)
        :await()
    end)

    checkCycleAwait("crossTaskCycle", function(make)
      local child = cordis.async(function()
        return make():await()
      end)()
      return child:await()
    end)

    cordis.await(root.fiber:dispose())
  end)

  it("rejects unsettled queued futures when outer notification task is cancelled", function()
    local host = U.host()
    if not host.capture then
      return
    end
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
      end,
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" } }):await()
    started(loader, provId)
    local entry = loader.store[provId]

    local gate, open = cordis.Future.withResolvers(host)
    local queuedFuture
    local offB
    offB = root:isolate("svc", accessGlobal("svc", "B")):on("internal/service", function(_, name)
      if name == "svc" then
        offB()
        queuedFuture = loader:update(provId, { isolate = { svc = "C" } })
        gate:await()
      end
    end)

    local scope = host.capture()
    local outerTask, cancel = cordis.future.start(host, scope, function()
      return loader:update(provId, { isolate = { svc = "B" } }):await()
    end)
    expect(cancel).to.be.ok()
    -- Ensure task has started and blocked on gate in deferred mode
    if queuedFuture == nil then
      cordis.tick(host)
    end
    expect(queuedFuture).to.be.ok()
    expect(cancel()).to.equal(true)
    expect(outerTask).to.reject("cancelled")

    open()
    expect(not entry._patching).to.equal(true)
    expect(entry._patchQueue).to.equal(nil)
    expect(queuedFuture:state()).to.equal("rejected")
    expect(queuedFuture).to.reject("cancelled")

    loader:update(provId, { isolate = { svc = "D" } }):await()
    expect(root.reflect.store[accessGlobal("svc", "D")]).to.be.ok()
    cordis.await(root.fiber:dispose())
  end)

  it("preserves queued update execution and option/fiber consistency when re-entrant await is rejected", function()
    local seenConfigs = {}
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
        ctx:on("internal/update", function(_, cfg)
          table.insert(seenConfigs, cfg.n)
        end)
      end,
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" }, config = { n = 0 } }):await()
    started(loader, provId)

    local queuedFuture
    local awaitOk
    local offB
    offB = root:isolate("svc", accessGlobal("svc", "B")):on("internal/service", function(_, name)
      if name == "svc" then
        offB()
        queuedFuture = loader:update(provId, { isolate = { svc = "C" }, config = { n = 2 } })
        awaitOk = pcall(function()
          queuedFuture:await()
        end)
      end
    end)

    loader:update(provId, { isolate = { svc = "B" }, config = { n = 1 } }):await()
    expect(awaitOk).to.equal(false)
    queuedFuture:await()
    loader:await():await()

    expect(queuedFuture:state()).to.equal("fulfilled")
    expect(seenConfigs).to.deep.equal({ 1, 2 })
    expect(loader.store[provId].options.isolate.svc).to.equal("C")
    expect(loader.store[provId].options.config.n).to.equal(2)
    expect(loader:expectFiber(provId).config.n).to.equal(2)

    -- Re-submitting (C, 2) stays consistent
    loader:update(provId, { isolate = { svc = "C" }, config = { n = 2 } }):await()
    expect(loader:expectFiber(provId).config.n).to.equal(2)
    cordis.await(root.fiber:dispose())
  end)

  it("allows awaiting an executed queued item in a later notify and keeps catch() consistent", function()
    local host = U.host()
    local gate, open = cordis.Future.withResolvers(host)
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
        ctx:on("internal/update", function(_, cfg)
          if cfg and cfg.waitGate then
            return gate
          end
          if cfg and cfg.failReconcile then
            error(cordis.Error.new("reconcile fail"))
          end
        end)
      end,
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" }, config = {} }):await()
    started(loader, provId)

    local fC, fD
    local offB
    offB = root:isolate("svc", accessGlobal("svc", "B")):on("internal/service", function(_, name)
      if name == "svc" then
        offB()
        fC = loader:update(provId, { isolate = { svc = "C" }, config = { waitGate = true } })
        fD = loader:update(provId, { isolate = { svc = "D" }, config = {} })
      end
    end)

    local awaitedCInD
    local offD
    offD = root:isolate("svc", accessGlobal("svc", "D")):on("internal/service", function(_, name)
      if name == "svc" then
        offD()
        open()
        fC:await()
        awaitedCInD = fC:state()
      end
    end)

    loader:update(provId, { isolate = { svc = "B" }, config = {} }):await()
    fC:await()
    fD:await()
    expect(awaitedCInD).to.equal("fulfilled")

    -- catch() consistency: awaiting recovered during notify throws, then returns "recovered" once settled
    local queued, recovered
    local firstAwaitOk
    local offD2
    offD2 = root:isolate("svc", accessGlobal("svc", "E")):on("internal/service", function(_, name)
      if name == "svc" then
        offD2()
        queued = loader:update(provId, { isolate = { svc = "F" }, config = { failReconcile = true } })
        recovered = queued:catch(function()
          return "recovered"
        end)
        firstAwaitOk = pcall(function()
          return recovered:await()
        end)
      end
    end)

    loader:update(provId, { isolate = { svc = "E" }, config = {} }):await()
    expect(firstAwaitOk).to.equal(false)
    expect(queued).to.reject("reconcile fail")
    expect(recovered:await()).to.equal("recovered")
    expect(recovered:await()).to.equal("recovered")
    cordis.await(root.fiber:dispose())
  end)

  it("rejects re-entrant :await() inside next() and finally() callbacks without deadlocking", function()
    local host = U.host()
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
      end,
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" } }):await()
    started(loader, provId)

    local function checkCallbackAwait(runAwait)
      loader:update(provId, { isolate = { svc = "A" } }):await()
      local queued
      local offB
      offB = root:isolate("svc", accessGlobal("svc", "B")):on("internal/service", function(_, name)
        if name == "svc" then
          offB()
          runAwait(function()
            queued = loader:update(provId, { isolate = { svc = "C" } })
            return queued
          end)
        end
      end)

      local outer = loader:update(provId, { isolate = { svc = "B" } })
      expect(outer).to.reject("cannot await")
      expect(queued).to.be.ok()
      queued:await()
      loader:await():await()
      expect(root.reflect.store[accessGlobal("svc", "C")]).to.be.ok()
    end

    checkCallbackAwait(function(make)
      return cordis.Future
        .resolve(host, nil)
        :next(function()
          return make():await()
        end)
        :await()
    end)

    checkCallbackAwait(function(make)
      return cordis.Future
        .resolve(host, nil)
        :finally(function()
          make():await()
        end)
        :await()
    end)

    cordis.await(root.fiber:dispose())
  end)

  it("converges innerFiber config when retrying the same options after cancelling active and queued updates", function()
    local host = U.host()
    if not host.capture then
      return
    end
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
      end,
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" }, config = { n = 0 } }):await()
    started(loader, provId)
    local entry = loader.store[provId]

    local gate, open = cordis.Future.withResolvers(host)
    local tC, tD
    local offB
    offB = root:isolate("svc", accessGlobal("svc", "B")):on("internal/service", function(_, name)
      if name == "svc" then
        offB()
        tC = loader:update(provId, { isolate = { svc = "C" }, config = { n = 2 } })
        tD = loader:update(provId, { isolate = { svc = "D" }, config = { n = 3 } })
      end
    end)

    local blockedInC = false
    local offC
    offC = root:isolate("svc", accessGlobal("svc", "C")):on("internal/service", function(_, name)
      if name == "svc" then
        offC()
        blockedInC = true
        gate:await()
      end
    end)

    local scope = host.capture()
    local outerTask, cancel = cordis.future.start(host, scope, function()
      return loader:update(provId, { isolate = { svc = "B" }, config = { n = 1 } }):await()
    end)
    expect(cancel).to.be.ok()
    if not blockedInC then
      cordis.tick(host)
    end
    expect(blockedInC).to.equal(true)
    expect(cancel()).to.equal(true)
    expect(outerTask).to.reject("cancelled")

    open()
    expect(tC:state()).to.equal("rejected")
    expect(tD:state()).to.equal("rejected")
    expect(entry.options.config.n).to.equal(3)
    expect(loader:expectFiber(provId).config.n).to.equal(1)

    -- Retry with the exact same target options (D, 3)
    loader:update(provId, { isolate = { svc = "D" }, config = { n = 3 } }):await()
    loader:await():await()
    expect(loader:expectFiber(provId).config.n).to.equal(3)
    expect(root.reflect.store[accessGlobal("svc", "D")]).to.be.ok()
    cordis.await(root.fiber:dispose())
  end)

  it("allows awaiting direct, derived, and combined queued updates during internal/update", function()
    local host = U.host()
    local root, loader
    local provId
    local results = {}
    root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
        ctx:on("internal/update", function(_, cfg)
          if cfg and cfg.mode == "next" then
            local t = loader:update(provId, { isolate = { svc = "C" }, config = { mode = "done" } })
            results.next = t:next(function()
              return "derived-ok"
            end):await()
          elseif cfg and cfg.mode == "catch" then
            local t = loader:update(provId, { isolate = { svc = "D" }, config = { mode = "done" } })
            results.catch = t:catch(function()
              return "unexpected"
            end):await()
          elseif cfg and cfg.mode == "all" then
            local t = loader:update(provId, { isolate = { svc = "E" }, config = { mode = "done" } })
            cordis.Future.all(host, { t }):await()
            results.all = true
          end
        end)
      end,
    })

    provId = loader:create({ name = "prov", isolate = { svc = "A" }, config = { mode = "init" } }):await()
    started(loader, provId)

    loader:update(provId, { isolate = { svc = "B" }, config = { mode = "next" } }):await()
    expect(results.next).to.equal("derived-ok")
    expect(root.reflect.store[accessGlobal("svc", "C")]).to.be.ok()

    loader:update(provId, { isolate = { svc = "B" }, config = { mode = "catch" } }):await()
    expect(results.catch).to.equal(nil)
    expect(root.reflect.store[accessGlobal("svc", "D")]).to.be.ok()

    loader:update(provId, { isolate = { svc = "B" }, config = { mode = "all" } }):await()
    expect(results.all).to.equal(true)
    expect(root.reflect.store[accessGlobal("svc", "E")]).to.be.ok()
    cordis.await(root.fiber:dispose())
  end)

  it("settles Future.all with its independent rejection even when another member is queued in notify", function()
    local host = U.host()
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
      end,
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" } }):await()
    started(loader, provId)

    local queued, combined, caught
    local offB
    offB = root:isolate("svc", accessGlobal("svc", "B")):on("internal/service", function(_, name)
      if name == "svc" then
        offB()
        queued = loader:update(provId, { isolate = { svc = "C" } })
        combined = cordis.Future.all(host, {
          queued,
          cordis.Future.reject(host, cordis.Error.new("independent rejection")),
        })
        local ok, err = pcall(function()
          combined:await()
        end)
        expect(ok).to.equal(false)
        caught = err
      end
    end)

    loader:update(provId, { isolate = { svc = "B" } }):await()
    queued:await()
    loader:await():await()

    expect(cordis.Error.messageOf(caught)).to.equal("independent rejection")
    expect(combined:state()).to.equal("rejected")
    expect(root.reflect.store[accessGlobal("svc", "C")]).to.be.ok()
    cordis.await(root.fiber:dispose())
  end)

  it("detaches stale waiter reactions on late-cycle abort and scales Future.all", function()
    local host = U.host()
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
      end,
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" } }):await()
    started(loader, provId)

    local pendingGate, openGate = cordis.Future.withResolvers(host)
    local queued, combined, caught
    local offB
    offB = root:isolate("svc", accessGlobal("svc", "B")):on("internal/service", function(_, name)
      if name == "svc" then
        offB()
        combined = cordis.Future.resolve(host, nil):next(function()
          queued = loader:update(provId, { isolate = { svc = "C" } })
          return cordis.Future.all(host, { queued, pendingGate })
        end)
        local ok, err = pcall(function()
          combined:await()
        end)
        expect(ok).to.equal(false)
        caught = err
      end
    end)

    loader:update(provId, { isolate = { svc = "B" } }):await()
    expect(cordis.Error.messageOf(caught):find("cannot await", 1, true)).to.be.ok()
    queued:await()
    expect(combined._reactions).to.equal(nil)
    openGate()
    combined:await()
    expect(combined:state()).to.equal("fulfilled")

    -- Large Future.all stays O(N)
    local list = {}
    local resolvers = {}
    for i = 1, 2000 do
      local f, res = cordis.Future.withResolvers(host)
      list[i] = f
      resolvers[i] = res
    end
    local bigAll = cordis.Future.all(host, list)
    for i = 1, 2000 do
      resolvers[i](i)
    end
    local out = bigAll:await()
    expect(out).to.have.length(2000)
    cordis.await(root.fiber:dispose())
  end)

  it("converges config and completes target notification when outer patch is cancelled with no queued items", function()
    local host = U.host()
    if not host.capture then
      return
    end
    local seenN
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
        ctx:on("internal/update", function(_, cfg)
          seenN = cfg.n
        end)
      end,
      consumer = { function() end, inject = { "svc" } },
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" }, config = { n = 0 } }):await()
    started(loader, provId)
    local cB = loader:create({ name = "consumer", isolate = { svc = "B" } }):await()

    local realmBEvents = {}
    root:isolate("svc", accessGlobal("svc", "B")):on("internal/service", function(_, name, value)
      if name == "svc" then
        table.insert(realmBEvents, type(value) == "table" and value.tag or cordis.null)
      end
    end)

    local gate, open = cordis.Future.withResolvers(host)
    local blockedInA = false
    local offA
    offA = root:isolate("svc", accessGlobal("svc", "A")):on("internal/service", function(_, name)
      if name == "svc" then
        offA()
        blockedInA = true
        gate:await()
      end
    end)

    local scope = host.capture()
    local outerTask, cancel = cordis.future.start(host, scope, function()
      return loader:update(provId, { isolate = { svc = "B" }, config = { n = 1 } }):await()
    end)
    expect(cancel).to.be.ok()
    if not blockedInA then
      cordis.tick(host)
    end
    expect(blockedInA).to.equal(true)
    expect(cancel()).to.equal(true)
    expect(outerTask).to.reject("cancelled")

    open()
    expect(seenN).to.equal(nil)
    expect(loader.store[provId].options.config.n).to.equal(1)
    expect(loader:expectFiber(provId).config.n).to.equal(0)

    -- Retry identical (B, { n = 1 }): converges config and finishes interrupted realm B notify
    loader:update(provId, { isolate = { svc = "B" }, config = { n = 1 } }):await()
    loader:await():await()
    expect(seenN).to.equal(1)
    expect(loader:expectFiber(provId).config.n).to.equal(1)
    expect(loader:expectFiber(cB).state).to.equal(FiberState.ACTIVE)
    expect(realmBEvents).to.deep.equal({ "prov" })
    cordis.await(root.fiber:dispose())
  end)

  it("allows late-adoption await during non-notifying internal/update", function()
    local host = U.host()
    local root, loader
    local provId
    local completed = false
    root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
        ctx:on("internal/update", function(_, cfg)
          if cfg and cfg.mode == "late" then
            local task = cordis.Future.resolve(host, nil):next(function()
              return loader:update(provId, { isolate = { svc = "C" }, config = { mode = "done" } })
            end)
            task:await()
            completed = true
          end
        end)
      end,
    })

    provId = loader:create({ name = "prov", isolate = { svc = "A" }, config = { mode = "init" } }):await()
    started(loader, provId)

    loader:update(provId, { isolate = { svc = "B" }, config = { mode = "late" } }):await()
    loader:await():await()

    expect(completed).to.equal(true)
    expect(root.reflect.store[accessGlobal("svc", "C")]).to.be.ok()
    expect(loader:expectFiber(provId).config.mode).to.equal("done")
    cordis.await(root.fiber:dispose())
  end)

  it("settles Future.all when a member rejects after Future.all construction", function()
    local host = U.host()
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
      end,
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" } }):await()
    started(loader, provId)

    local queued, combined, caught
    local offB
    offB = root:isolate("svc", accessGlobal("svc", "B")):on("internal/service", function(_, name)
      if name == "svc" then
        offB()
        queued = loader:update(provId, { isolate = { svc = "C" } })
        local independent, _, reject = cordis.Future.withResolvers(host)
        combined = cordis.Future.all(host, { queued, independent })
        reject(cordis.Error.new("post-construct rejection"))
        local ok, err = pcall(function()
          combined:await()
        end)
        expect(ok).to.equal(false)
        caught = err
      end
    end)

    loader:update(provId, { isolate = { svc = "B" } }):await()
    queued:await()
    loader:await():await()

    expect(cordis.Error.messageOf(caught)).to.equal("post-construct rejection")
    expect(combined:state()).to.equal("rejected")
    expect(root.reflect.store[accessGlobal("svc", "C")]).to.be.ok()
    cordis.await(root.fiber:dispose())
  end)

  it("settles 8000-member Future.all in linear time without quadratic reaction scanning", function()
    local host = U.host()
    local list, resolvers = {}, {}
    for i = 1, 8000 do
      local f, res = cordis.Future.withResolvers(host)
      list[i] = f
      resolvers[i] = res
    end
    local t0 = os.clock()
    local bigAll = cordis.Future.all(host, list)
    for i = 1, 8000 do
      resolvers[i](i)
    end
    local out = bigAll:await()
    local elapsed = os.clock() - t0
    expect(out).to.have.length(8000)
    expect(out[8000]).to.equal(8000)
    expect(elapsed < 0.5).to.equal(true)
  end)

  it("preserves _pendingNotify across two consecutive cancellations until final retry succeeds", function()
    local host = U.host()
    if not host.capture then
      return
    end
    local seenN
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
        ctx:on("internal/update", function(_, cfg)
          seenN = cfg.n
        end)
      end,
      consumer = { function() end, inject = { "svc" } },
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" }, config = { n = 0 } }):await()
    started(loader, provId)
    local cB = loader:create({ name = "consumer", isolate = { svc = "B" } }):await()

    local realmBEvents = {}
    root:isolate("svc", accessGlobal("svc", "B")):on("internal/service", function(_, name, value)
      if name == "svc" then
        table.insert(realmBEvents, type(value) == "table" and value.tag or cordis.null)
      end
    end)

    local gate1, open1 = cordis.Future.withResolvers(host)
    local gate2, open2 = cordis.Future.withResolvers(host)
    local hitsA = 0
    local offA
    offA = root:isolate("svc", accessGlobal("svc", "A")):on("internal/service", function(_, name)
      if name == "svc" then
        hitsA = hitsA + 1
        if hitsA == 1 then
          gate1:await()
        elseif hitsA == 2 then
          offA()
          gate2:await()
        end
      end
    end)

    local scope1 = host.capture()
    local task1, cancel1 = cordis.future.start(host, scope1, function()
      return loader:update(provId, { isolate = { svc = "B" }, config = { n = 1 } }):await()
    end)
    if hitsA < 1 then
      cordis.tick(host)
    end
    expect(hitsA).to.equal(1)
    expect(cancel1()).to.equal(true)
    expect(task1).to.reject("cancelled")
    open1()

    -- Second attempt replays _pendingNotify on realm A and gets cancelled a second time
    local scope2 = host.capture()
    local task2, cancel2 = cordis.future.start(host, scope2, function()
      return loader:update(provId, { isolate = { svc = "B" }, config = { n = 1 } }):await()
    end)
    if hitsA < 2 then
      cordis.tick(host)
    end
    expect(hitsA).to.equal(2)
    expect(cancel2()).to.equal(true)
    expect(task2).to.reject("cancelled")
    open2()

    -- Final clean retry completes pending realm B notify and activates consumer
    loader:update(provId, { isolate = { svc = "B" }, config = { n = 1 } }):await()
    loader:await():await()
    expect(seenN).to.equal(1)
    expect(loader:expectFiber(provId).config.n).to.equal(1)
    expect(loader:expectFiber(cB).state).to.equal(FiberState.ACTIVE)
    expect(realmBEvents).to.deep.equal({ "prov" })
    cordis.await(root.fiber:dispose())
  end)

  it("propagates actual Future.all rejection instead of stale late-cycle error", function()
    local host = U.host()
    local root, loader = boot({
      prov = function(ctx)
        ctx:provide("svc", { tag = "prov" })
      end,
    })

    local provId = loader:create({ name = "prov", isolate = { svc = "A" } }):await()
    started(loader, provId)

    local queued, combined, caught
    local offB
    offB = root:isolate("svc", accessGlobal("svc", "B")):on("internal/service", function(_, name)
      if name == "svc" then
        offB()
        local member, resolve = cordis.Future.withResolvers(host)
        local other, _, reject = cordis.Future.withResolvers(host)
        combined = cordis.Future.all(host, { member, other })
        cordis.Future.resolve(host, nil):_next(function()
          queued = loader:update(provId, { isolate = { svc = "C" } })
          resolve(queued)
          reject(cordis.Error.new("independent rejection"))
        end)
        local ok, err = pcall(function()
          combined:await()
        end)
        expect(ok).to.equal(false)
        caught = err
      end
    end)

    loader:update(provId, { isolate = { svc = "B" } }):await()
    queued:await()
    loader:await():await()

    expect(combined:state()).to.equal("rejected")
    expect(cordis.Error.messageOf(caught)).to.equal("independent rejection")
    expect(root.reflect.store[accessGlobal("svc", "C")]).to.be.ok()
    cordis.await(root.fiber:dispose())
  end)

  it("settles 2000 derived Futures adopting a shared gate via Future.all in linear time", function()
    local host = U.host()
    local gate, openGate = cordis.Future.withResolvers(host)
    local tasks = {}
    for i = 1, 2000 do
      tasks[i] = cordis.Future.resolve(host, i):next(function(v)
        return gate:next(function()
          return v
        end)
      end)
    end
    local all = cordis.Future.all(host, tasks)
    local t0 = os.clock()
    local waiter = cordis.Future.resolve(host, nil):next(function()
      openGate(true)
    end)
    local out = all:await()
    waiter:await()
    local elapsed = os.clock() - t0
    expect(out).to.have.length(2000)
    expect(out[2000]).to.equal(2000)
    expect(elapsed < 0.5).to.equal(true)
  end)

  it("constructs long pending next() chains in linear time while an unrelated waiter is blocked", function()
    local host = U.host()
    local blocker, openBlocker = cordis.Future.withResolvers(host)
    local waiterDone, markWaiterDone = cordis.Future.withResolvers(host)
    local startedWait = false
    host.spawn(function()
      startedWait = true
      blocker:await()
      markWaiterDone(true)
    end)
    if not startedWait then
      cordis.tick(host)
    end
    expect(startedWait).to.equal(true)

    local head, resolveHead = cordis.Future.withResolvers(host)
    local chain = head
    local t0 = os.clock()
    for _ = 1, 4000 do
      chain = chain:next(function(v)
        return v + 1
      end)
    end
    local buildElapsed = os.clock() - t0
    expect(buildElapsed < 0.2).to.equal(true)

    resolveHead(0)
    openBlocker(true)
    expect(chain:await()).to.equal(4000)
    waiterDone:await()
  end)
end)
