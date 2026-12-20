-- Tests for fixes to upstream behavior (docs/deviations.md). Each case
-- fails against the upstream behaviour at the commit in UPSTREAM.
local cordis = require("cordis")
local U = require("kit.util")
local spy = require("kit.spy")
local FiberState = cordis.FiberState

describe("fix-type deviations", function()
  -- fiber.ts:329,355 registers the effect wrapper only after setup
  it("an unload started inside effect setup still disposes that effect", function()
    local root = U.root()
    local fiber = cordis.await(root:use(function() end))
    local cleanup = spy.fn()
    fiber.ctx:effect(function()
      -- unloads the owner synchronously while this setup is still running
      fiber:dispose()
      return cleanup
    end)
    U.sleep(0)
    expect(fiber.state).to.equal(FiberState.DISPOSED)
    expect(cleanup.calls).to.have.length(1)
  end)

  it("a failed synchronous setup leaves no wrapper behind", function()
    local root = U.root()
    local fiber = cordis.await(root:use(function() end))
    local before = #fiber:getEffects()
    expect(function()
      fiber.ctx:effect(function()
        error(cordis.Error.new("setup failed"))
      end)
    end).to.throw("setup failed")
    expect(#fiber:getEffects()).to.equal(before)
  end)

  -- fiber.ts:231-234 only checks `uid`; effects created while UNLOADING
  -- escape the `_unload` snapshot (`:492`)
  it("effects cannot be created while the fiber is unloading", function()
    local root = U.root()
    root.logger.error = spy.fn()
    local leaked = spy.fn()
    local result = {}
    local fiber = root:use(function(ctx)
      return function()
        result.state = ctx.fiber.state
        result.ok, result.err = pcall(function()
          ctx:effect(function()
            return leaked
          end)
        end)
      end
    end)
    cordis.await(fiber)
    cordis.await(fiber:restart())
    expect(result.state).to.equal(FiberState.UNLOADING)
    expect(result.ok).to.equal(false)
    expect(result.err.message).to.equal("cannot create effect on inactive context")
    expect(fiber.state).to.equal(FiberState.ACTIVE)
    -- nothing leaked into the reloaded fiber: only the component's own disposer
    expect(fiber._disposables:length()).to.equal(1)
  end)

  -- fiber.ts:172,178 publishes internal/plugin before `dispose` exists
  it("internal/plugin observers see a fiber that can already be disposed", function()
    local root = U.root()
    local seen = {}
    root:on("internal/plugin", function(fiber)
      if fiber.uid ~= nil then
        seen[#seen + 1] = fiber.dispose ~= nil
      end
    end)
    local fiber = root:use(function() end)
    expect(seen).to.deep.equal({ true })
    cordis.await(fiber)
  end)

  -- events.ts:119-124 with fiber.ts:188: one throwing observer on the
  -- dispose path skips unregistration and the epoch update
  it("a throwing internal/plugin observer does not interrupt disposal", function()
    local root = U.root()
    local logged = spy.fn()
    root.logger.error = logged
    local later = spy.fn()
    root:on("internal/plugin", function(fiber)
      if fiber.uid == nil then
        error(cordis.Error.new("observer failed"))
      end
    end)
    root:on("internal/plugin", later)
    local cleanup = spy.fn()
    local component = function()
      return cleanup
    end
    local fiber = cordis.await(root:use(component))
    later:reset()
    cordis.await(fiber:dispose())
    expect(later.calls).to.have.length(1)
    expect(root.registry:has(component)).to.equal(false)
    expect(cleanup.calls).to.have.length(1)
    expect(fiber.state).to.equal(FiberState.DISPOSED)
    expect(logged.calls).to.have.length(1)
  end)
end)

describe("release fixes: trace, effects, services, registry", function()
  it("invokes cordis.async and callable-table Service methods through trace proxies and preserves 0 returns", function()
    local root = U.root()
    local MySvc = cordis.class("MySvc", cordis.Service)
    function MySvc:constructor(ctx)
      cordis.Service.constructor(self, ctx, "mysvc")
      self.base = 10
    end
    MySvc.fetch = cordis.async(function(self, x)
      U.sleep(0)
      return self.base + x
    end)
    MySvc.functor = setmetatable({ tag = "ok" }, {
      __call = function(callable, svc, x)
        return callable.tag .. ":" .. tostring(svc.base + x)
      end,
    })
    function MySvc:noop() end
    function MySvc:multi()
      return nil, "second"
    end

    cordis.await(root:use(MySvc))
    expect(root.mysvc:fetch(32):await()).to.equal(42)
    expect(root.mysvc:functor(5)).to.equal("ok:15")
    expect(select("#", root.mysvc:noop())).to.equal(0)
    local n = select("#", root.mysvc:multi())
    local a, b = root.mysvc:multi()
    expect(n).to.equal(2)
    expect(a).to.equal(nil)
    expect(b).to.equal("second")
  end)

  it("settles disposal when an async-suspending effect setup is disposed and its disposer throws", function()
    local root = U.root()
    root.logger.error = spy.fn()
    local fiber = cordis.await(root:use(function() end))
    local gate, open = cordis.Future.withResolvers(U.host())
    local setupDone = false
    cordis.async(function()
      fiber.ctx:effect(function()
        gate:await()
        setupDone = true
        return function()
          error(cordis.Error.new("disposer boom"))
        end
      end)
    end)()
    U.sleep(0)
    local disposing = fiber:dispose()
    U.sleep(0)
    open()
    cordis.await(disposing)
    expect(setupDone).to.equal(true)
    expect(fiber.state).to.equal(FiberState.DISPOSED)
    expect(root.logger.error.calls).to.have.length(1)
  end)

  it("rolls back service binding when an internal/service observer throws during provide", function()
    local root = U.root()
    local shouldThrow = true
    root:on("internal/service", function(_, name)
      if name == "svc" and shouldThrow then
        error(cordis.Error.new("observer boom"))
      end
    end)
    expect(function()
      root:provide("svc", { v = 1 })
    end).to.throw("observer boom")
    expect(root.svc).to.equal(nil)
    shouldThrow = false
    root:provide("svc", { v = 2 })
    expect(root.svc.v).to.equal(2)
    cordis.await(root:close())
  end)

  it("completes all dependency transitions during deactivation even when one observer throws", function()
    local root = U.root()
    root:on("internal/service", function(_, name, val)
      if name == "s1" and val == nil then
        error(cordis.Error.new("s1 deactivate boom"))
      end
    end)
    root:provide("s1", { v = 1 })
    root:provide("s2", { v = 2 })
    local c1 = cordis.await(root:inject({ "s1" }, function() end))
    local c2 = cordis.await(root:inject({ "s2" }, function() end))
    pcall(function()
      root:close()
    end)
    cordis.await(root:close())
    expect(c1.state).to.equal(FiberState.DISPOSED)
    expect(c2.state).to.equal(FiberState.DISPOSED)
    expect(root.fiber.state).to.equal(FiberState.DISPOSED)
  end)

  it("waits for a natively blocking manual disposer before reaching DISPOSED", function()
    local root = U.root()
    local latch = U.host().latch()
    local finished = false
    local disposeEffect
    local fiber = cordis.await(root:use(function(ctx)
      disposeEffect = ctx:effect(function()
        return function()
          latch:wait()
          finished = true
        end
      end)
    end))
    cordis.async(function()
      disposeEffect()
    end)()
    U.sleep(0)
    local disposing = fiber:dispose()
    U.sleep(0)
    expect(finished).to.equal(false)
    expect(fiber.state).to.equal(FiberState.UNLOADING)
    latch:open()
    cordis.await(disposing)
    expect(finished).to.equal(true)
    expect(fiber.state).to.equal(FiberState.DISPOSED)
  end)

  it("joins cleanup requested during setup or started through the awaited disposer", function()
    local root = U.root()
    local gate1, open1 = cordis.Future.withResolvers(U.host())
    local gate2, open2 = cordis.Future.withResolvers(U.host())
    local done1 = false
    local fiber = cordis.await(root:use(function() end))
    cordis.async(function()
      fiber.ctx:effect(function()
        gate1:await()
        return cordis.async(function()
          gate2:await()
          done1 = true
        end)
      end)
    end)()
    U.sleep(0)
    local disposing = fiber:dispose()
    U.sleep(0)
    open1()
    U.sleep(0)
    expect(done1).to.equal(false)
    expect(fiber.state).to.equal(FiberState.UNLOADING)
    open2()
    cordis.await(disposing)
    expect(done1).to.equal(true)
    expect(fiber.state).to.equal(FiberState.DISPOSED)

    local gate, _, reject = cordis.Future.withResolvers(U.host())
    local calls = 0
    local off = root:effect(function()
      return cordis.async(function()
        calls = calls + 1
        gate:await()
      end)
    end)
    local alias = off:await()
    local first = alias()
    expect(first:state()).to.equal("pending")
    expect(alias()).to.equal(nil)
    expect(off()).to.equal(nil)
    local close = root:close()
    U.sleep(0)
    expect(close:state()).to.equal("pending")
    local reason = {}
    reject(reason)
    local ok, err = pcall(first.await, first)
    expect(ok).to.equal(false)
    expect(rawequal(err, reason)).to.equal(true)
    close:await()
    expect(calls).to.equal(1)
  end)

  it("runs all remaining iterator disposers in reverse order even when earlier ones fail", function()
    local root = U.root()
    local order = {}
    local disposeSync = root:effect(cordis.iter(function(yield)
      yield(function()
        order[#order + 1] = 1
      end)
      yield(function()
        order[#order + 1] = 2
        error(cordis.Error.new("d2 boom"))
      end)
      yield(function()
        order[#order + 1] = 3
        error(cordis.Error.new("d3 boom"))
      end)
    end))
    local ok, err = pcall(disposeSync)
    expect(ok).to.equal(false)
    expect(err).to.be.instanceof(cordis.AggregateError)
    expect(order).to.deep.equal({ 3, 2, 1 })

    local asyncOrder = {}
    local disposeAsync = root:effect(cordis.iter(function(yield)
      yield(function()
        asyncOrder[#asyncOrder + 1] = "first"
      end)
      yield(cordis.async(function()
        U.sleep(0)
        asyncOrder[#asyncOrder + 1] = "second"
        error(cordis.Error.new("async fail"))
      end))
    end))
    local p = disposeAsync()
    expect(p).to.reject("async fail")
    expect(asyncOrder).to.deep.equal({ "second", "first" })
  end)

  it("does not strand a failed component in LOADING when a log exporter throws", function()
    local root = U.root()
    local cleaned = 0
    root.logger:exporter({
      levels = { default = 3 },
      export = function()
        error("exporter boom")
      end,
    })
    local fiber = root:use(function(ctx)
      ctx:effect(function()
        return function()
          cleaned = cleaned + 1
        end
      end)
      error(cordis.Error.new("apply boom"))
    end)
    expect(fiber:await()).to.reject("apply boom")
    expect(fiber.state).to.equal(FiberState.FAILED)
    expect(cleaned).to.equal(1)
    cordis.await(root:close())
    expect(fiber.state).to.equal(FiberState.DISPOSED)
  end)

  it("revalidates selected service implementation after reentrant check callback", function()
    local root = U.root()
    local withdraw1
    withdraw1 = root:provide("svc", { ver = 1 }, function()
      withdraw1()
      root:provide("svc", { ver = 2 })
      return true
    end)
    local seen
    local consumer = cordis.await(root:inject({ "svc" }, function(ctx)
      seen = ctx.svc.ver
    end))
    expect(root.svc.ver).to.equal(2)
    expect(seen).to.equal(2)
    expect(consumer.ctx.svc.ver).to.equal(2)
  end)

  it("awaits async rollback disposers before settling fiber:dispose() when asyncIter fails", function()
    local root = U.root()
    root.logger.error = spy.fn()
    local rollbackStarted, markRollbackStarted = cordis.Future.withResolvers(U.host())
    local gate, open = cordis.Future.withResolvers(U.host())
    local cleanupFinished = false
    local fiber = root:use(cordis.asyncIter(function(yield)
      yield(cordis.async(function()
        markRollbackStarted()
        gate:await()
        cleanupFinished = true
      end))
      U.sleep(0)
      error(cordis.Error.new("iter boom"))
    end))
    cordis.await(rollbackStarted)
    local disposing = fiber:dispose()
    U.sleep(0)
    expect(cleanupFinished).to.equal(false)
    expect(fiber.state).to.equal(FiberState.UNLOADING)
    open()
    cordis.await(disposing)
    expect(cleanupFinished).to.equal(true)
    expect(fiber.state).to.equal(FiberState.DISPOSED)
  end)

  it("accepts proto objects, metatable __index apply tables, and callable proto proxies in registry", function()
    local root = U.root()
    local seen = {}
    local protoComp = cordis.proto.create(nil, {
      apply = function()
        seen[#seen + 1] = "proto"
      end,
    })
    local mtComp = setmetatable({}, {
      __index = {
        apply = function()
          seen[#seen + 1] = "mt"
        end,
      },
    })
    local boundComp = root.reflect:bind(function()
      seen[#seen + 1] = "bound"
    end)

    cordis.await(root:use(protoComp))
    cordis.await(root:use(mtComp))
    cordis.await(root:use(boundComp))
    expect(seen).to.deep.equal({ "proto", "mt", "bound" })
  end)

  -- events.ts:70-75 shares one _next closure across local internal/update listeners,
  -- allowing an earlier listener calling next() twice to bypass a later listener's veto
  it("internal/update rejects duplicate next() and preserves a later listener veto", function()
    local root = U.root()
    local applyCount = 0
    local vetoCount = 0
    local fiber = cordis.await(root:use(function(ctx)
      applyCount = applyCount + 1
      ctx:on("internal/update", function(_, _, nextFn)
        nextFn()
        return nextFn()
      end)
      ctx:on("internal/update", function()
        vetoCount = vetoCount + 1
        return nil
      end)
    end, { value = 1 }))

    expect(applyCount).to.equal(1)
    expect(function()
      fiber:update({ value = 2 })
    end).to.throw("next() called multiple times")
    U.sleep(0)
    expect(vetoCount).to.equal(1)
    expect(applyCount).to.equal(1)
  end)

  it("internal/update rejects continuations from outer local listener frames", function()
    local root = U.root()
    local applyCount = 0
    local outerNext
    local fiber = cordis.await(root:use(function(ctx)
      applyCount = applyCount + 1
      ctx:on("internal/update", function(_, _, nextFn)
        outerNext = nextFn
        return nextFn()
      end)
      ctx:on("internal/update", function()
        return outerNext()
      end)
    end, { value = 1 }))

    expect(applyCount).to.equal(1)
    expect(function()
      fiber:update({ value = 2 })
    end).to.throw("next() called multiple times")
    U.sleep(0)
    expect(applyCount).to.equal(1)
  end)
end)

describe("P1 lifecycle fixes: #9, #10, #11", function()
  -- #9: registry membership & fiber state stay consistent when replacement observers throw
  it("keeps registry membership and all fibers consistent when internal/replace throws", function()
    local root = U.root()
    local disposeOld = spy.fn()
    local old = spy.fn(function()
      return disposeOld
    end)
    local nextC = spy.fn()
    local f1 = cordis.await(root:use(old, "a"))
    local f2 = cordis.await(root:use(old, "b"))

    local throwOnFirst = true
    local off = root:on("internal/replace", function(fiber)
      if throwOnFirst and fiber == f1 then
        throwOnFirst = false
        error(cordis.Error.new("replace observer boom"))
      end
    end)

    expect(function()
      root.registry:replace(old, nextC)
    end).to.throw("replace observer boom")
    off()

    cordis.await(f1:await())
    cordis.await(f2:await())

    local nextRt = root.registry:get(nextC)
    expect(nextRt).to.be.ok()
    expect(root.registry.size).to.equal(1)
    expect(root.registry:get(old)).to.equal(nextRt)
    expect(nextRt.fibers:length()).to.equal(2)
    expect(f1.runtime).to.equal(nextRt)
    expect(f2.runtime).to.equal(nextRt)
    expect(f1.state).to.equal(FiberState.ACTIVE)
    expect(f2.state).to.equal(FiberState.ACTIVE)
    expect(disposeOld.calls).to.have.length(2)
    expect(nextC.calls).to.have.length(2)

    cordis.await(f1:dispose())
    expect(root.registry:has(nextC)).to.equal(true)
    cordis.await(f2:dispose())
    expect(root.registry.size).to.equal(0)
  end)

  it("keeps target runtime registered if an earlier fiber disposes itself during internal/replace", function()
    local root = U.root()
    local old = function() end
    local nextC = spy.fn()
    local f1 = cordis.await(root:use(old, "a"))
    local f2 = cordis.await(root:use(old, "b"))

    local off = root:on("internal/replace", function(fiber)
      if fiber == f1 then
        fiber:dispose()
      end
    end)

    root.registry:replace(old, nextC)
    off()
    cordis.await(f1:await())
    cordis.await(f2:await())

    local nextRt = root.registry:get(nextC)
    expect(nextRt).to.be.ok()
    expect(root.registry.size).to.equal(1)
    expect(nextRt.fibers:length()).to.equal(1)
    expect(f2.runtime).to.equal(nextRt)
    expect(f2.state).to.equal(FiberState.ACTIVE)
    expect(nextC.calls).to.have.length(1)
  end)

  it("does not mutate registry membership if newComponent.inject throws during replace", function()
    local root = U.root()
    local old = function() end
    local f1 = cordis.await(root:use(old))
    local oldRt = f1.runtime
    local badNext = setmetatable({
      apply = function() end,
    }, {
      __index = function(_, k)
        if k == "inject" then
          error(cordis.Error.new("bad inject getter"))
        end
      end,
    })

    expect(function()
      root.registry:replace(old, badNext)
    end).to.throw("bad inject getter")

    expect(root.registry.size).to.equal(1)
    expect(root.registry:get(old)).to.equal(oldRt)
    expect(root.registry:has(badNext)).to.equal(false)
    expect(f1.runtime).to.equal(oldRt)
    expect(oldRt.fibers:length()).to.equal(1)
  end)

  it("does not double-restart fibers when internal/replace re-entrantly replaces into a third component", function()
    local root = U.root()
    local old = function() end
    local nextC = spy.fn()
    local thirdC = spy.fn()
    local f1 = cordis.await(root:use(old, "a"))
    local f2 = cordis.await(root:use(old, "b"))

    local reentered = false
    local off = root:on("internal/replace", function(fiber)
      if not reentered and fiber == f1 then
        reentered = true
        root.registry:replace(nextC, thirdC)
      end
    end)

    root.registry:replace(old, nextC)
    off()
    cordis.await(f1:await())
    cordis.await(f2:await())

    local thirdRt = root.registry:get(thirdC)
    expect(thirdRt).to.be.ok()
    expect(root.registry.size).to.equal(1)
    expect(f1.runtime).to.equal(thirdRt)
    expect(f2.runtime).to.equal(thirdRt)
    expect(nextC.calls).to.have.length(0)
    expect(thirdC.calls).to.have.length(2)
  end)

  it("re-resolves membership when newComponent.inject getter re-entrantly registers oldComponent", function()
    local root = U.root()
    local old = spy.fn()
    local f1 = cordis.await(root:use(old, "a"))
    local f2
    local reentered = false
    local nextC = setmetatable({
      apply = spy.fn(),
    }, {
      __index = function(_, k)
        if k == "inject" then
          if not reentered then
            reentered = true
            f2 = root:use(old, "b")
          end
          return {}
        end
      end,
    })

    root.registry:replace(old, nextC)
    cordis.await(f1:await())
    cordis.await(f2:await())

    local nextRt = root.registry:get(nextC)
    expect(nextRt).to.be.ok()
    expect(root.registry.size).to.equal(1)
    expect(root.registry:get(old)).to.equal(nextRt)
    expect(nextRt.fibers:length()).to.equal(2)
    expect(f1.runtime).to.equal(nextRt)
    expect(f2.runtime).to.equal(nextRt)
    expect(nextC.apply.calls).to.have.length(2)

    cordis.await(f1:dispose())
    expect(root.registry.size).to.equal(1)
    expect(root.registry:has(nextC)).to.equal(true)
    cordis.await(f2:dispose())
    expect(root.registry.size).to.equal(0)
  end)

  it("guards re-entrant same-runtime replacement using shared apply callback", function()
    local root = U.root()
    root:provide("b", { ok = true })
    local old = function() end
    local sharedApply = spy.fn()
    local compA = { inject = { "a" }, apply = sharedApply }
    local compB = { inject = { "b" }, apply = sharedApply }

    local f1 = cordis.await(root:use(old, "1"))
    local f2 = cordis.await(root:use(old, "2"))

    local reentered = false
    local off = root:on("internal/replace", function(fiber)
      if not reentered and fiber == f1 then
        reentered = true
        root.registry:replace(compA, compB)
      end
    end)

    root.registry:replace(old, compA)
    off()
    cordis.await(f1:await())
    cordis.await(f2:await())

    expect(cordis.proto.ownKeys(f1.inject)).to.deep.equal({ "b" })
    expect(cordis.proto.ownKeys(f2.inject)).to.deep.equal({ "b" })
    expect(f1.state).to.equal(FiberState.ACTIVE)
    expect(f2.state).to.equal(FiberState.ACTIVE)
    expect(sharedApply.calls).to.have.length(2)
  end)

  it("propagates a single false error from internal/replace directly without wrapping in AggregateError", function()
    local root = U.root()
    local old = function() end
    local nextC = function() end
    cordis.await(root:use(old))

    local off = root:on("internal/replace", function()
      error(false, 0)
    end)

    local ok, err = pcall(function()
      root.registry:replace(old, nextC)
    end)
    off()
    expect(ok).to.equal(false)
    expect(err).to.equal(false)
  end)

  -- #10: cancelled initialization Future on a live fiber must fail the fiber, not activate it
  it("fails a live fiber whose initialization rejects with future.CANCELLED", function()
    local root = U.root()
    local logged = spy.fn()
    root.logger.error = logged
    local cleaned = spy.fn()
    local dependentStarted = spy.fn()

    local fiber = root:use(function(ctx)
      ctx:provide("svc", { ok = true })
      ctx:effect(function()
        return cleaned
      end)
      return cordis.Future.reject(U.host(), cordis.future.CANCELLED)
    end)
    local dep = root:inject({ "svc" }, dependentStarted)

    local err = expect(fiber:await()).to.reject()
    expect(err).to.equal(cordis.future.CANCELLED)
    expect(fiber.state).to.equal(FiberState.FAILED)
    expect(fiber.error).to.equal(cordis.future.CANCELLED)
    expect(cleaned.calls).to.have.length(1)
    expect(dependentStarted.calls).to.have.length(0)
    expect(dep.state).to.equal(FiberState.PENDING)
    expect(logged.calls).to.have.length(1)
  end)

  -- #11: status observer exceptions must not abort lifecycle transitions or teardown
  it("completes lifecycle transitions, reload, and async teardown when internal/status throws", function()
    local root = U.root()
    local logged = spy.fn()
    root.logger.error = logged
    local secondStatus = spy.fn()
    local cleaned = false
    local gate, openGate = cordis.Future.withResolvers(U.host())

    root:on("internal/status", function(f)
      if f.runtime then
        error(cordis.Error.new("status observer boom"))
      end
    end)
    -- EventsService:emit() stops at first throwing listener
    root:on("internal/status", secondStatus)

    local runs = 0
    local fiber = root:use(function(ctx)
      runs = runs + 1
      ctx:provide("svc", { n = runs })
      return function()
        if runs == 2 then
          gate:await()
          cleaned = true
        end
      end
    end)

    expect(cordis.await(fiber:await())).to.equal(fiber)
    expect(fiber.state).to.equal(FiberState.ACTIVE)
    expect(fiber.error).to.equal(nil)
    expect(secondStatus.calls).to.have.length(0)
    expect(#logged.calls >= 2).to.equal(true)

    local restarting = fiber:restart()
    cordis.await(restarting)
    expect(fiber.state).to.equal(FiberState.ACTIVE)
    expect(runs).to.equal(2)

    local disposing = fiber:dispose()
    U.sleep(0)
    expect(cleaned).to.equal(false)
    expect(fiber.state).to.equal(FiberState.UNLOADING)
    openGate()
    cordis.await(disposing)
    expect(cleaned).to.equal(true)
    expect(fiber.state).to.equal(FiberState.DISPOSED)

    -- PENDING -> DISPOSED with throwing internal/status
    local pending = root:inject({ "never-provided" }, function() end)
    expect(pending.state).to.equal(FiberState.PENDING)
    cordis.await(pending:dispose())
    expect(pending.state).to.equal(FiberState.DISPOSED)

    -- EventsService:emit() still propagates first error directly to non-status callers
    local probeSecond = spy.fn()
    root:on("probe", function()
      error(cordis.Error.new("probe boom"))
    end)
    root:on("probe", probeSecond)
    expect(function()
      root:emit("probe")
    end).to.throw("probe boom")
    expect(probeSecond.calls).to.have.length(0)
  end)
end)

describe("P2 correctness fixes", function()
  -- #13: serialize concurrent Fiber:update() invocations
  it("serializes concurrent async internal/update calls so stale config cannot overwrite newer config", function()
    local root = U.root()
    local host = U.host()
    local gate1, open1 = cordis.Future.withResolvers(host)
    local gate2, open2 = cordis.Future.withResolvers(host)
    local started1, markStarted1 = cordis.Future.withResolvers(host)
    local committed = {}
    local applied = {}

    local fiber = cordis.await(root:use(function(ctx, cfg)
      applied[#applied + 1] = cfg.value
      ctx:on(
        "internal/update",
        cordis.async(function(_, nextCfg)
          if nextCfg.value == 1 then
            markStarted1()
            gate1:await()
          elseif nextCfg.value == 2 then
            gate2:await()
          end
          committed[#committed + 1] = nextCfg.value
        end)
      )
    end, { value = 0 }))

    local u1 = fiber:update({ value = 1 })
    started1:await()
    -- u2 arrives while u1's async internal/update is still pending
    local u2 = fiber:update({ value = 2 })
    -- u2 must wait for u1 instead of committing { value = 2 } while u1 is still running
    expect(fiber.config.value).to.equal(1)
    open2()
    U.sleep(0)
    expect(committed).to.deep.equal({})

    open1()
    cordis.Future.all(host, { u1, u2 }):await()
    expect(committed).to.deep.equal({ 1, 2 })
    expect(fiber.config.value).to.equal(2)
  end)

  it("serializes concurrent async internal/update calls that proceed to next() and handles rejections", function()
    local root = U.root()
    local host = U.host()
    local gate1, open1 = cordis.Future.withResolvers(host)
    local started1, markStarted1 = cordis.Future.withResolvers(host)
    local applied = {}

    local fiber = cordis.await(root:use(function(ctx, cfg)
      applied[#applied + 1] = cfg.value
      ctx:on(
        "internal/update",
        cordis.async(function(_, nextCfg, nextFn)
          if nextCfg.value == 1 then
            markStarted1()
            gate1:await()
            if nextCfg.fail then
              error(cordis.Error.new("update 1 failed"))
            end
          end
          return nextFn()
        end)
      )
    end, { value = 0 }))

    local u1 = fiber:update({ value = 1, fail = true })
    started1:await()
    local u2 = fiber:update({ value = 2 })
    open1()
    local settled = cordis.Future.allSettled(host, { u1, u2 }):await()
    expect(settled[1].status).to.equal("rejected")
    expect(settled[2].status).to.equal("fulfilled")
    expect(fiber.config.value).to.equal(2)
    expect(applied[#applied]).to.equal(2)
  end)

  it("generation-guards superseded Fiber:update() across yielding config resolution", function()
    local root = U.root()
    local host = U.host()
    local gate1, open1 = cordis.Future.withResolvers(host)
    local paused1, markPaused1 = cordis.Future.withResolvers(host)
    local commits = {}
    local applied = {}

    local fiber = cordis.await(root:use(function(_, cfg)
      applied[#applied + 1] = cfg.value
    end, { value = 0 }, {
      config = function(_, cfg, resolve)
        if cfg.value == 1 then
          markPaused1()
          gate1:await()
        end
        return resolve(cfg)
      end,
      commit = function(_, cfg)
        commits[#commits + 1] = cfg.value
      end,
    }))

    local u1 = cordis.async(function()
      return fiber:update({ value = 1 })
    end)()
    paused1:await()
    cordis.await(fiber:update({ value = 2 }))
    open1()
    cordis.await(u1)
    expect(commits).to.deep.equal({ 2 })
    expect(fiber.config.value).to.equal(2)
    expect(applied).to.deep.equal({ 0, 2 })
  end)

  -- upstream #403: an update whose config fails to resolve does not
  -- supersede an older valid update still resolving its config
  it("keeps a valid update when a newer one fails config resolution", function()
    local root = U.root()
    local host = U.host()
    local gate1, open1 = cordis.Future.withResolvers(host)
    local paused1, markPaused1 = cordis.Future.withResolvers(host)
    local commits = {}
    local fiber = cordis.await(root:use(function() end, { value = 0 }, {
      config = function(_, cfg, resolve)
        if cfg.value == 1 then
          markPaused1()
          gate1:await()
        elseif cfg.value == 2 then
          error(cordis.Error.new("invalid config"))
        end
        return resolve(cfg)
      end,
      commit = function(_, cfg)
        commits[#commits + 1] = cfg.value
      end,
    }))

    local u1 = cordis.async(function()
      return fiber:update({ value = 1 })
    end)()
    paused1:await()
    expect(function()
      fiber:update({ value = 2 })
    end).to.throw("invalid config")
    open1()
    cordis.await(u1)
    expect(commits).to.deep.equal({ 1 })
    expect(fiber.config.value).to.equal(1)
  end)

  -- upstream #476: an update resuming from config resolution after the
  -- fiber was disposed does not commit
  it("does not commit an update resolving its config across dispose", function()
    local root = U.root()
    local host = U.host()
    local gate, open = cordis.Future.withResolvers(host)
    local paused, markPaused = cordis.Future.withResolvers(host)
    local commits = {}
    local fiber = cordis.await(root:use(function() end, { value = 0 }, {
      config = function(_, cfg, resolve)
        if cfg.value == 3 then
          markPaused()
          gate:await()
        end
        return resolve(cfg)
      end,
      commit = function(_, cfg)
        commits[#commits + 1] = cfg.value
      end,
    }))

    local u3 = cordis.async(function()
      return fiber:update({ value = 3 })
    end)()
    paused:await()
    cordis.await(fiber:dispose())
    open()
    expect(u3).to.reject("inactive context")
    expect(commits).to.deep.equal({})
    expect(fiber.config.value).to.equal(0)
    expect(fiber.state).to.equal(FiberState.DISPOSED)
  end)

  -- two direct updates paused in config resolution run internal/update in
  -- FIFO order, not concurrently
  it("serializes direct updates that both paused resolving their config", function()
    local root = U.root()
    local host = U.host()
    local gate1, open1 = cordis.Future.withResolvers(host)
    local gate2, open2 = cordis.Future.withResolvers(host)
    local seq = {}
    local fiber = cordis.await(root:use(function(ctx)
      ctx:on(
        "internal/update",
        cordis.async(function(_, cfg)
          seq[#seq + 1] = "listen-start:" .. cfg.value
          U.sleep(20)
          seq[#seq + 1] = "listen-end:" .. cfg.value
        end)
      )
    end, { value = 0 }, {
      config = function(_, cfg, resolve)
        if cfg.value == 1 then
          gate1:await()
        elseif cfg.value == 2 then
          gate2:await()
        end
        return resolve(cfg)
      end,
    }))

    local u1 = cordis.async(function()
      return fiber:update({ value = 1 })
    end)()
    local u2 = cordis.async(function()
      return fiber:update({ value = 2 })
    end)()
    U.sleep(0)
    open1()
    U.sleep(0)
    expect(seq).to.deep.equal({ "listen-start:1" })
    open2()
    cordis.Future.all(host, { u1, u2 }):await()
    expect(seq).to.deep.equal({ "listen-start:1", "listen-end:1", "listen-start:2", "listen-end:2" })
    expect(fiber.config.value).to.equal(2)
  end)

  -- a fiber that finished loading while the update resolved its config
  -- goes through internal/update, not a direct restart
  it("re-reads the loaded state after config resolution", function()
    local root = U.root()
    local host = U.host()
    local gate, open = cordis.Future.withResolvers(host)
    local paused, markPaused = cordis.Future.withResolvers(host)
    local applied, updates = {}, {}
    local fiber = root:plugin({
      inject = { "dep" },
      apply = function(ctx, cfg)
        applied[#applied + 1] = cfg.value
        ctx:on("internal/update", function(_, nextCfg)
          -- veto the restart
          updates[#updates + 1] = nextCfg.value
        end)
      end,
    }, { value = 0 }, {
      config = function(_, cfg, resolve)
        if cfg.value == 1 then
          markPaused()
          gate:await()
        end
        return resolve(cfg)
      end,
    })
    U.sleep(0)
    expect(fiber.state).to.equal(FiberState.PENDING)

    local u = cordis.async(function()
      return fiber:update({ value = 1 })
    end)()
    paused:await()
    root:provide("dep", "value")
    cordis.await(fiber)
    expect(applied).to.deep.equal({ 0 })
    open()
    cordis.await(u)
    expect(updates).to.deep.equal({ 1 })
    expect(applied).to.deep.equal({ 0 })
  end)

  it("serializes >=3 concurrent updates with sync middle update without deadlocking", function()
    local root = U.root()
    local host = U.host()
    local gate1, open1 = cordis.Future.withResolvers(host)
    local started1, markStarted1 = cordis.Future.withResolvers(host)
    local log = {}

    local fiber = cordis.await(root:use(function(ctx)
      ctx:on("internal/update", function(_, nextCfg)
        if nextCfg.value == 1 then
          return cordis.async(function()
            markStarted1()
            gate1:await()
            log[#log + 1] = "done:1"
          end)()
        end
        log[#log + 1] = "done:" .. nextCfg.value
      end)
    end, { value = 0 }))

    local u1 = fiber:update({ value = 1 })
    started1:await()
    local u2 = fiber:update({ value = 2 })
    local u3 = fiber:update({ value = 3 })
    open1()
    cordis.Future.all(host, { u1, u2, u3 }):await()
    expect(log).to.deep.equal({ "done:1", "done:2", "done:3" })
    expect(fiber.config.value).to.equal(3)
  end)

  it("preserves FIFO ordering across >=4 concurrent updates when intermediate updates are async", function()
    local root = U.root()
    local host = U.host()
    local gate1, open1 = cordis.Future.withResolvers(host)
    local gate2, open2 = cordis.Future.withResolvers(host)
    local started1, markStarted1 = cordis.Future.withResolvers(host)
    local started2, markStarted2 = cordis.Future.withResolvers(host)
    local log = {}

    local fiber = cordis.await(root:use(function(ctx, cfg)
      log[#log + 1] = "apply:" .. cfg.value
      ctx:on(
        "internal/update",
        cordis.async(function(_, nextCfg, nextFn)
          log[#log + 1] = "start:" .. nextCfg.value
          if nextCfg.value == 1 then
            markStarted1()
            gate1:await()
          elseif nextCfg.value == 2 then
            markStarted2()
            gate2:await()
          end
          log[#log + 1] = "end:" .. nextCfg.value
          if nextCfg.restart then
            return nextFn()
          end
        end)
      )
    end, { value = 0 }))

    local u1 = fiber:update({ value = 1 })
    started1:await()
    local u2 = fiber:update({ value = 2 })
    local u3 = fiber:update({ value = 3 })
    open1()
    started2:await()
    local u4 = fiber:update({ value = 4, restart = true })
    open2()
    cordis.Future.all(host, { u1, u2, u3, u4 }):await()
    expect(log).to.deep.equal({
      "apply:0",
      "start:1",
      "end:1",
      "start:2",
      "end:2",
      "start:3",
      "end:3",
      "start:4",
      "end:4",
      "apply:4",
    })
    expect(fiber.config.value).to.equal(4)
  end)

  it("raises a fiber update cycle error on re-entrant await inside async internal/update", function()
    local root = U.root()
    local host = U.host()
    local gate, open = cordis.Future.withResolvers(host)
    local caught
    local fiber
    fiber = cordis.await(root:use(function(ctx)
      ctx:on(
        "internal/update",
        cordis.async(function(_, nextCfg)
          if nextCfg.value == 1 then
            cordis.tick(host)
            local ok, err = pcall(function()
              fiber:update({ value = 2 }):await()
            end)
            caught = not ok and err or nil
            open()
          end
        end)
      )
    end, { value = 0 }))

    local u1 = fiber:update({ value = 1 })
    gate:await()
    cordis.await(u1)
    expect(caught ~= nil).to.equal(true)
    expect(cordis.Error.messageOf(caught)).to.equal("cannot await a re-entrant fiber update")
  end)

  it("rejects re-entrant await inside async internal/update without tick regardless of queue history", function()
    local host = U.host()
    local root = U.root()
    local gate0, open0 = cordis.Future.withResolvers(host)
    local started0, markStarted0 = cordis.Future.withResolvers(host)
    local gate1, open1 = cordis.Future.withResolvers(host)
    local caught = {}
    local fiber
    fiber = cordis.await(root:use(function(ctx)
      ctx:on(
        "internal/update",
        cordis.async(function(_, nextCfg)
          if nextCfg.value == 0 then
            markStarted0()
            gate0:await()
          elseif nextCfg.value == 1 or nextCfg.value == 2 then
            local ok, err = pcall(function()
              fiber:update({ value = nextCfg.value * 10 }):await()
            end)
            caught[nextCfg.value] = not ok and err or nil
            if nextCfg.value == 1 then
              open1()
            end
          end
        end)
      )
    end, { value = -1 }))

    -- Unqueued async re-entrant await (no cordis.tick)
    local u1 = fiber:update({ value = 1 })
    gate1:await()
    cordis.await(u1)
    expect(caught[1] ~= nil).to.equal(true)
    expect(cordis.Error.messageOf(caught[1])).to.equal("cannot await a re-entrant fiber update")

    -- Queued async re-entrant await behind u0 (no cordis.tick)
    local u0 = fiber:update({ value = 0 })
    started0:await()
    local u2 = fiber:update({ value = 2 })
    open0()
    cordis.Future.all(host, { u0, u2 }):await()
    expect(caught[2] ~= nil).to.equal(true)
    expect(cordis.Error.messageOf(caught[2])).to.equal("cannot await a re-entrant fiber update")
  end)

  it("allows synchronous internal/update to await nested update even when previously queued", function()
    local host = U.host()
    local root = U.root()
    local gate0, open0 = cordis.Future.withResolvers(host)
    local started0, markStarted0 = cordis.Future.withResolvers(host)
    local seen = {}
    local fiber
    fiber = cordis.await(root:use(function(ctx)
      ctx:on("internal/update", function(_, nextCfg)
        if nextCfg.value == 0 then
          return cordis.async(function()
            markStarted0()
            gate0:await()
            seen[#seen + 1] = 0
          end)()
        elseif nextCfg.value == 1 then
          fiber:update({ value = 2 }):await()
        end
        seen[#seen + 1] = nextCfg.value
      end)
    end, { value = -1 }))

    local u0 = fiber:update({ value = 0 })
    started0:await()
    local u1 = fiber:update({ value = 1 })
    open0()
    cordis.Future.all(host, { u0, u1 }):await()
    expect(seen).to.deep.equal({ 0, 2, 1 })
    expect(fiber.config.value).to.equal(2)
  end)

  it("settles re-entrant returned fiber:update Futures (direct and derived) while keeping FIFO", function()
    local host = U.host()
    for _, withTick in ipairs({ false, true }) do
      for _, variant in ipairs({ "direct", "next", "all" }) do
        local root = U.root()
        local order = {}
        local gateExt, openExt = cordis.Future.withResolvers(host)
        local fiber
        local uExt
        fiber = cordis.await(root:use(function(ctx)
          ctx:on(
            "internal/update",
            cordis.async(function(_, nextCfg)
              order[#order + 1] = nextCfg.value
              if nextCfg.value == 1 then
                if withTick then
                  cordis.tick(host)
                end
                uExt = fiber:update({ value = 99 })
                local u2 = fiber:update({ value = 2 })
                if variant == "direct" then
                  return u2
                elseif variant == "next" then
                  return u2:next(function()
                    return "derived"
                  end)
                else
                  return cordis.Future.all(host, { u2 })
                end
              elseif nextCfg.value == 99 then
                gateExt:await()
              end
            end)
          )
        end, { value = 0 }))

        local u1 = fiber:update({ value = 1 })
        -- u1 must settle once uExt (if unblocked) and u2 finish
        U.sleep(0)
        openExt()
        cordis.await(u1)
        expect(uExt ~= nil).to.equal(true)
        cordis.await(uExt)
        expect(order).to.deep.equal({ 1, 99, 2 })
        expect(fiber.config.value).to.equal(2)
        cordis.await(root.fiber:dispose())
      end
    end

    -- Also verify synchronous internal/update returning fiber:update({ value = 2 })
    local root = U.root()
    local syncOrder = {}
    local fiber
    fiber = cordis.await(root:use(function(ctx)
      ctx:on("internal/update", function(_, nextCfg)
        syncOrder[#syncOrder + 1] = nextCfg.value
        if nextCfg.value == 1 then
          return fiber:update({ value = 2 })
        end
      end)
    end, { value = 0 }))
    cordis.await(fiber:update({ value = 1 }))
    expect(syncOrder).to.deep.equal({ 1, 2 })
    expect(fiber.config.value).to.equal(2)
  end)

  it("serializes yielding commit and yielding synchronous internal/update in FIFO order", function()
    local host = U.host()
    -- Case A: yielding commit callback
    local root1 = U.root()
    local gateCommit, openCommit = cordis.Future.withResolvers(host)
    local startedCommit, markStartedCommit = cordis.Future.withResolvers(host)
    local commitLog = {}
    local fCommit = cordis.await(root1:use(function() end, { value = 0 }, {
      commit = function(_, cfg)
        if cfg.value == 1 then
          markStartedCommit()
          gateCommit:await()
        end
        commitLog[#commitLog + 1] = cfg.value
      end,
    }))
    local c1 = cordis.async(function()
      return fCommit:update({ value = 1 })
    end)()
    startedCommit:await()
    local c2 = fCommit:update({ value = 2 })
    openCommit()
    cordis.Future.all(host, { c1, c2 }):await()
    expect(commitLog).to.deep.equal({ 1, 2 })
    expect(fCommit.config.value).to.equal(2)

    -- Case B: yielding synchronous internal/update listener
    local root2 = U.root()
    local gateSync, openSync = cordis.Future.withResolvers(host)
    local startedSync, markStartedSync = cordis.Future.withResolvers(host)
    local listenerDone = {}
    local fSync = cordis.await(root2:use(function(ctx)
      ctx:on("internal/update", function(_, cfg)
        if cfg.value == 1 then
          markStartedSync()
          gateSync:await()
        end
        listenerDone[#listenerDone + 1] = cfg.value
      end)
    end, { value = 0 }))
    local s1 = cordis.async(function()
      return fSync:update({ value = 1 })
    end)()
    startedSync:await()
    local s2 = fSync:update({ value = 2 })
    openSync()
    cordis.Future.all(host, { s1, s2 }):await()
    expect(listenerDone).to.deep.equal({ 1, 2 })
    expect(fSync.config.value).to.equal(2)
  end)

  -- #15: Fiber:leak preserves raw disposer identity
  it("transfers raw disposer ownership via Fiber:leak()", function()
    local root = U.root()
    local cleanup = spy.fn()
    local source = cordis.await(root:use(function()
      return cleanup
    end))
    local target = cordis.await(root:use(function() end))

    expect(source:leak(cleanup)).to.equal(true)
    expect(source:leak(cleanup)).to.equal(false)
    target.ctx:effect(function()
      return cleanup
    end)

    cordis.await(source:dispose())
    expect(cleanup).to.have.length(0)
    cordis.await(target:dispose())
    expect(cleanup).to.have.length(1)
  end)

  -- #16: clear _store references on consumer disposal
  it("releases _store service references when a consumer fiber is disposed", function()
    local root = U.root()
    local weak = setmetatable({}, { __mode = "v" })
    local function createProvider()
      local payload = { secret = "large-impl" }
      weak.payload = payload
      return root:use(function(ctx)
        ctx:provide("ephemeral", payload)
      end)
    end
    local provider = cordis.await(createProvider())

    local activeConsumer = cordis.await(root:inject({ "ephemeral" }, function() end))
    local pendingConsumer = root:inject({ "ephemeral", "neverProvided" }, function() end)
    U.sleep(0)
    expect(activeConsumer.state).to.equal(FiberState.ACTIVE)
    expect(pendingConsumer.state).to.equal(FiberState.PENDING)

    -- Dispose consumers first, then dispose provider while still holding consumer references
    cordis.await(activeConsumer:dispose())
    cordis.await(pendingConsumer:dispose())
    expect(activeConsumer._store).to.equal(nil)
    expect(pendingConsumer._store).to.equal(nil)
    expect(activeConsumer:pending()).to.deep.equal({})
    expect(pendingConsumer:pending()).to.deep.equal({})

    cordis.await(provider:dispose())
    provider = nil
    collectgarbage()
    collectgarbage()
    expect(weak.payload).to.equal(nil)

    -- Guard _store re-check if check() fails and logger exporter synchronously disposes consumer
    local targetFiber
    local disposePending = true
    root.logger:exporter({
      levels = { default = 3 },
      export = function(msg)
        if disposePending and targetFiber and msg.args[1] and tostring(msg.args[1]):find("check%-boom") then
          disposePending = false
          targetFiber:dispose()
        end
      end,
    })
    targetFiber = root:inject({ "checkedSvc" }, function() end)
    root:provide("checkedSvc", { v = 1 }, function()
      error(cordis.Error.new("check-boom"))
    end)
    U.sleep(0)
    U.sleep(0)
    expect(targetFiber.state).to.equal(FiberState.DISPOSED)
    expect(targetFiber._store).to.equal(nil)
  end)

  -- #17: skip unregistered log exporters mid-dispatch
  it("skips log exporters unregistered mid-dispatch and visits newly added ones", function()
    local root = U.root()
    root.logger.exporters:clear()
    local seen = {}
    local disposeSecond, disposeThird

    root.logger:exporter({
      levels = { default = 3 },
      export = function(msg)
        seen[#seen + 1] = "first:" .. msg.args[1]
        if disposeSecond then
          disposeSecond()
          disposeSecond = nil
          disposeThird = root.logger:exporter({
            levels = { default = 3 },
            export = function(m)
              seen[#seen + 1] = "third:" .. m.args[1]
            end,
          })
        end
      end,
    })
    disposeSecond = root.logger:exporter({
      levels = { default = 3 },
      export = function(msg)
        seen[#seen + 1] = "second:" .. msg.args[1]
      end,
    })

    root.logger:info("hello")
    expect(seen).to.deep.equal({ "first:hello", "third:hello" })
    if disposeThird then
      disposeThird()
    end
  end)

  -- #18: safe listener removal during filter evaluation
  it("safely handles listener removal inside Context.filter during emit, bail, and resolve", function()
    local root = U.root()
    local S = cordis.symbols
    for _, mode in ipairs({ "emit", "bail", "resolve" }) do
      local calls = {}
      local c1 = root:extend({ tag = 1 })
      local c2 = root:extend({ tag = 2 })
      local c3 = root:extend({ tag = 3 })
      local off1, off2, off3
      off1 = c1:on("filt", function()
        calls[#calls + 1] = 1
      end)
      off2 = c2:on("filt", function()
        calls[#calls + 1] = 2
      end)
      off3 = c3:on("filt", function()
        calls[#calls + 1] = 3
        return "hit-3"
      end)

      local thisArg = cordis.proto.create(root)
      thisArg[S.filter] = function(_, target)
        if target.tag == 1 then
          off2()
          return true
        end
        return target.tag == 3
      end

      if mode == "emit" then
        root:emit(thisArg, "filt")
        expect(calls).to.deep.equal({ 1, 3 })
      elseif mode == "bail" then
        local res = root:bail(thisArg, "filt")
        expect(res).to.equal("hit-3")
        expect(calls).to.deep.equal({ 1, 3 })
      else
        local _, hooks = root.events:resolve("emit", thisArg, "filt")
        expect(#hooks).to.equal(2)
        expect(hooks[1].ctx).to.equal(c1)
        expect(hooks[2].ctx).to.equal(c3)

        -- Also verify resolve omits an earlier already-accepted hook removed by a later filter evaluation
        local thisArgLate = cordis.proto.create(root)
        thisArgLate[S.filter] = function(_, target)
          if target.tag == 3 then
            off1()
            return true
          end
          return target.tag == 1
        end
        local _, lateHooks = root.events:resolve("emit", thisArgLate, "filt")
        expect(#lateHooks).to.equal(1)
        expect(lateHooks[1].ctx).to.equal(c3)
      end

      off1()
      off2()
      off3()
    end
  end)

  -- #19: rawequal for framework sentinels and Future self-resolution (keeping false bail excluded)
  it("uses rawequal for framework sentinels and Future self-resolution while excluding false bail", function()
    local root = U.root()
    local host = U.host()
    local eqCalls = 0
    local deceptive = setmetatable({ ok = true }, {
      __eq = function()
        eqCalls = eqCalls + 1
        return true
      end,
    })
    local throwingEq = setmetatable({ ok = true }, {
      __call = function() end,
      __eq = function()
        error("should not invoke __eq")
      end,
    })

    -- bail keeps false excluded and does not trigger __eq on user tables
    local bailOrder = {}
    root:on("eq-bail", function()
      bailOrder[#bailOrder + 1] = "false"
      return false
    end)
    root:on("eq-bail", function()
      bailOrder[#bailOrder + 1] = "deceptive"
      return deceptive
    end)
    local bailed = root:bail("eq-bail")
    expect(rawequal(bailed, deceptive)).to.equal(true)
    expect(bailOrder).to.deep.equal({ "false", "deceptive" })
    expect(eqCalls).to.equal(0)

    -- thisArg with throwing __eq does not trigger __eq in isThisArg
    local receivedThis
    root:on("eq-this", function(arg)
      receivedThis = arg
    end)
    root:emit(throwingEq, "eq-this")
    expect(rawequal(receivedThis, throwingEq)).to.equal(true)

    -- Future.resolve / resolveWith does not trigger __eq on self-resolution check
    local resolved1 = cordis.Future.resolve(host, deceptive):await()
    expect(rawequal(resolved1, deceptive)).to.equal(true)
    local resolved2 = cordis.Future.resolve(host, throwingEq):await()
    expect(rawequal(resolved2, throwingEq)).to.equal(true)
    expect(eqCalls).to.equal(0)

    -- Actual self-resolution still rejects
    local f, resolve = cordis.Future.withResolvers(host)
    resolve(f)
    expect(f).to.reject("cannot resolve a future with itself")

    -- Fiber:_execute does not trigger __eq when returning a table with __eq
    local f2 = cordis.await(root:use(function()
      return throwingEq
    end))
    expect(f2.state).to.equal(FiberState.ACTIVE)

    -- Fiber:_reload does not trigger __eq when rejecting with a table carrying __eq
    root.logger.error = spy.fn()
    local f3 = root:use(function()
      error(throwingEq, 0)
    end)
    expect(f3:await()).to.reject()
    expect(f3.state).to.equal(FiberState.FAILED)

    -- Reading a Service property holding a table with throwing __eq does not invoke __eq
    local dataThrowingEq = setmetatable({ ok = true }, {
      __eq = function()
        error("should not invoke __eq")
      end,
    })
    local PropSvc = cordis.class("EqPropSvc", cordis.Service)
    function PropSvc:constructor(ctx)
      cordis.Service.constructor(self, ctx, "eqprop")
      self.payload = throwingEq
      self.dataPayload = dataThrowingEq
      self.deceptive = deceptive
    end
    cordis.await(root:use(PropSvc))
    expect(type(root.eqprop.payload)).to.equal("table")
    expect(rawequal(root.eqprop.dataPayload, dataThrowingEq)).to.equal(true)
    expect(rawequal(root.eqprop.deceptive, deceptive)).to.equal(true)
    expect(eqCalls).to.equal(0)

    -- Logger.format does not invoke __eq on user tables carrying __eq
    local formatted = cordis.Logger.format({}, { name = "test", args = { "val", throwingEq } })
    expect(type(formatted)).to.equal("string")

    -- Metatable carrying a throwing __eq on its own metatable must not run in framework identity checks
    local mtWithThrowingEq = setmetatable({
      __call = function() end,
    }, {
      __eq = function()
        error("MT_EQ_CALLED")
      end,
    })
    local objWithBadMt = setmetatable({}, mtWithThrowingEq)
    local ordered = require("cordis.ordered")
    expect(rawequal(cordis.Future.resolve(host, objWithBadMt):await(), objWithBadMt)).to.equal(true)
    expect(cordis.Future.is(objWithBadMt)).to.equal(false)
    expect(require("cordis.future").AsyncFunction.is(objWithBadMt)).to.equal(false)
    expect(ordered.Map.is(objWithBadMt)).to.equal(false)
    expect(ordered.Set.is(objWithBadMt)).to.equal(false)
    expect(require("cordis.list").is(objWithBadMt)).to.equal(false)
    expect(root.events.listeners(setmetatable({ ctx = root, _hooks = {} }, mtWithThrowingEq), "none")).to.deep.equal({})
    expect(root.reflect.getImpl(setmetatable({ ctx = root, store = {} }, mtWithThrowingEq), "none")).to.equal(nil)
    expect(root.registry.keys(setmetatable({ ctx = root, _internal = ordered.Map.new() }, mtWithThrowingEq))).to.deep.equal({})
    local dispBadMtFiber = cordis.await(root:use(function()
      return objWithBadMt
    end))
    -- the returned disposer is the one entry of the component execution
    expect(#dispBadMtFiber:getEffects()).to.equal(1)
    cordis.await(dispBadMtFiber:dispose())

    -- Inject.resolve(false) and { inject = false } keep empty inject map compatibility
    expect(cordis.proto.ownKeys(cordis.Inject.resolve(false))).to.deep.equal({})
    local falseInjectFiber = cordis.await(root:use({
      inject = false,
      apply = function() end,
    }))
    expect(falseInjectFiber.state).to.equal(FiberState.ACTIVE)

    -- Registry:replace() with callable tables carrying __eq and throwing error tables with __eq
    local c1 = setmetatable({}, getmetatable(throwingEq))
    local c2 = setmetatable({}, getmetatable(throwingEq))
    local rFiber = cordis.await(root:use(c1))
    local offReplace = root:on("internal/replace", function(fiber)
      if rawequal(fiber, rFiber) then
        error(throwingEq, 0)
      end
    end)
    local okReplace, errReplace = pcall(function()
      root.registry:replace(c1, c2)
    end)
    offReplace()
    expect(okReplace).to.equal(false)
    expect(rawequal(errReplace, throwingEq)).to.equal(true)
    cordis.await(rFiber:await())
    expect(root.registry:has(c2)).to.equal(true)
  end)

  -- #22: roll back empty runtime after failed fiber registration
  it("removes newly created empty runtime when fiber registration fails during parent unload", function()
    local root = U.root()
    local Comp = function() end
    local res = {}
    local parent = cordis.await(root:use(function(ctx)
      return function()
        res.beforeSize = root.registry.size
        res.ok, res.err = pcall(function()
          ctx:use(Comp)
        end)
      end
    end))
    cordis.await(parent:restart())
    expect(res.ok).to.equal(false)
    expect(res.err.message).to.equal("cannot create effect on inactive context")
    expect(root.registry:has(Comp)).to.equal(false)
    expect(root.registry.size).to.equal(res.beforeSize)
  end)

  -- #23: invalidate shadowed child mixin caches by actual resolved source
  it("invalidates cached mixin methods when a shadowed source method on a child context changes", function()
    local root = U.root()
    local Svc = cordis.class("ShadowMixinSvc")
    function Svc:constructor(tag)
      self.tag = tag
    end
    function Svc:ping()
      return self.tag .. ":v1"
    end

    local rootInst = Svc.new("root")
    local childInst = Svc.new("child")
    childInst.ping = function(self)
      return self.tag .. ":b1"
    end

    local rootTarget = cordis.proto._state[root].target
    cordis.proto.defineOwn(rootTarget, "shadowSrc", rootInst)
    root:mixin("shadowSrc", { "ping" })

    -- 1. rootHandler path: child context shadows shadowSrc
    local child = root:extend({ shadowSrc = childInst })
    expect(root:ping()).to.equal("root:v1")
    expect(child:ping()).to.equal("child:b1")

    -- Replace shadowed method on childInst: child:ping() must see b2, not stale b1
    childInst.ping = function(self)
      return self.tag .. ":b2"
    end
    expect(child:ping()).to.equal("child:b2")
    expect(root:ping()).to.equal("root:v1")

    -- 2. Custom proxy wrapping child (tests noShadowKey target check in rootHandler)
    local wrappedChild = cordis.proto.proxy(child, {})
    expect(wrappedChild:ping()).to.equal("child:b2")
    childInst.ping = function(self)
      return self.tag .. ":b3"
    end
    expect(wrappedChild:ping()).to.equal("child:b3")

    -- 3. reflect.handler path directly
    local reflect = require("cordis.reflect")
    local plainBase = cordis.proto.create(nil, {
      reflect = root.reflect,
      events = root.events,
      [cordis.symbols.isolate] = root[cordis.symbols.isolate],
      shadowSrc = rootInst,
    })
    local plainChild = cordis.proto.create(plainBase, { shadowSrc = childInst })
    local rProxy = cordis.proto.proxy(plainChild, reflect.handler)
    expect(rProxy:ping()).to.equal("child:b3")
    childInst.ping = function(self)
      return self.tag .. ":b4"
    end
    expect(rProxy:ping()).to.equal("child:b4")

    -- 4. Plain Lua table inheriting from root (protoState[ctx] == nil via receiver)
    local luaChild = setmetatable({ shadowSrc = childInst }, { __index = root })
    expect(cordis.proto.get(root, "ping", luaChild)(luaChild)).to.equal("child:b4")
    childInst.ping = function(self)
      return self.tag .. ":b5"
    end
    expect(cordis.proto.get(root, "ping", luaChild)(luaChild)).to.equal("child:b5")
    local altInst = Svc.new("alt")
    altInst.ping = function(self)
      return self.tag .. ":alt1"
    end
    luaChild.shadowSrc = altInst
    expect(cordis.proto.get(root, "ping", luaChild)(luaChild)).to.equal("alt:alt1")
    expect(root:ping()).to.equal("root:v1")
  end)

  -- `[Service.tracker] = false` opts out of tracing like nil, instead of
  -- reaching `createTraceable` / `tr.noShadow` with a boolean on the root fast path
  it("treats a false service tracker as no tracker", function()
    local Bar = cordis.class("Bar")
    function Bar:hello()
      return "hi"
    end
    local root = U.root()
    local bar = Bar.new()
    rawset(bar, cordis.Service.tracker, false)
    root.bar = bar
    expect(root.bar:hello()).to.equal("hi")
    root:mixin("bar", { "hello" })
    expect(root:hello()).to.equal("hi")
  end)

  -- a component rejecting without a reason still fails its fiber
  it("fails a fiber whose component rejects with nil", function()
    local host = U.host()
    local root = U.root()
    local fiber = root:plugin(function()
      return cordis.Future.reject(host, nil)
    end)
    expect(fiber:await()).to.reject()
    expect(fiber.state).to.equal(FiberState.FAILED)
    expect(fiber.error).never.to.equal(nil)
  end)

  -- upstream #414: a failing rollback of a failed effect setup neither
  -- replaces the setup error nor goes unreported
  describe("effect setup rollback", function()
    local function capture(root)
      local logged = {}
      root.logger:exporter({
        levels = { default = 3 },
        export = function(msg)
          logged[#logged + 1] = msg
        end,
      })
      return logged
    end

    it("rethrows the setup error over a throwing rollback, which is logged", function()
      local root = U.root()
      local logged = capture(root)
      local fiber = cordis.await(root:use(function() end))
      expect(function()
        fiber.ctx:effect(cordis.iter(function(yield)
          yield(function()
            error(cordis.Error.new("B"))
          end)
          error(cordis.Error.new("A"))
        end))
      end).to.throw("A")
      expect(#logged).to.equal(1)
    end)

    it("logs a rejecting asynchronous rollback once", function()
      local host = U.host()
      local root = U.root()
      local logged = capture(root)
      local fiber = cordis.await(root:use(function() end))
      expect(function()
        fiber.ctx:effect(cordis.iter(function(yield)
          yield(function()
            return cordis.Future.reject(host, cordis.Error.new("B"))
          end)
          error(cordis.Error.new("A"))
        end))
      end).to.throw("A")
      U.sleep(0)
      expect(#logged).to.equal(1)
    end)

    it("leaves a rejecting rollback joined by the unloading owner to the owner", function()
      local host = U.host()
      local root = U.root()
      local logged = capture(root)
      local fiber = cordis.await(root:use(function() end))
      expect(function()
        fiber.ctx:effect(cordis.iter(function(yield)
          yield(function()
            return cordis.Future.reject(host, cordis.Error.new("B"))
          end)
          -- the owner unloads, joining this cleanup, while setup still runs
          fiber:dispose()
          error(cordis.Error.new("A"))
        end))
      end).to.throw("A")
      cordis.await(fiber:await())
      U.sleep(0)
      expect(fiber.state).to.equal(FiberState.DISPOSED)
      expect(#logged).to.equal(1)
    end)

    it("leaves a rejecting async rollback to an owner that joined during suspended setup", function()
      local host = U.host()
      local root = U.root()
      local logged = capture(root)
      local fiber = cordis.await(root:use(function() end))
      local gate = host.latch()
      fiber.ctx:effect(cordis.asyncIter(function(yield)
        yield(function()
          return cordis.Future.reject(host, cordis.Error.new("B"))
        end)
        gate:wait()
        error(cordis.Error.new("A"))
      end))
      U.sleep(0)
      -- the owner unloads, joining the cleanup, while setup is suspended
      local unloading = fiber:dispose()
      gate:open()
      cordis.await(unloading)
      U.sleep(0)
      expect(fiber.state).to.equal(FiberState.DISPOSED)
      expect(#logged).to.equal(1)
    end)
  end)

  -- upstream #418: the disposers a component collects are disposed in LIFO
  -- order, one after another; its other effects are disposed concurrently
  describe("component effect order (upstream #418)", function()
    local function slow(seq, name)
      return cordis.async(function()
        seq[#seq + 1] = name .. "-start"
        U.sleep(100)
        seq[#seq + 1] = name .. "-end"
      end)
    end
    local function indexOf(list, value)
      for i, v in ipairs(list) do
        if v == value then
          return i
        end
      end
    end

    it(
      "component iterator disposes yielded effects in LIFO order and non-yielded effects concurrently",
      U.withTimers(function(root)
        local seq = {}
        local fiber = root:use(cordis.iter(function(yield, ctx)
          ctx:effect(function()
            return slow(seq, "p1")
          end, "p1")
          local y1 = ctx:effect(function()
            return slow(seq, "y1")
          end, "y1")
          yield(y1)
          yield(slow(seq, "y2"))
          ctx:on("custom-event", function() end)
        end))
        cordis.await(fiber)
        expect(fiber:getEffects()).to.deep.equal({
          { label = "p1", children = {} },
          { label = "apply", children = { { label = "y1", children = {} } } },
          { label = 'ctx.on("custom-event")', children = {} },
        })

        local unloading = fiber:dispose()
        U.advance(50)
        local started = { seq[1], seq[2] }
        table.sort(started)
        expect(#seq).to.equal(2)
        expect(started).to.deep.equal({ "p1-start", "y2-start" })
        U.advance(50)
        expect(indexOf(seq, "p1-end")).to.be.ok()
        expect(indexOf(seq, "y1-start")).to.be.ok()
        expect(indexOf(seq, "y1-end")).to.equal(nil)
        expect(indexOf(seq, "y2-end") < indexOf(seq, "y1-start")).to.equal(true)
        U.advance(100)
        cordis.await(unloading)
        expect(indexOf(seq, "y1-end")).to.be.ok()
        expect(fiber:getEffects()).to.deep.equal({})
      end)
    )

    it(
      "async component iterator rolls back yielded effects in LIFO order on failure",
      U.withTimers(function(root)
        root.logger:exporter({ levels = { default = 3 }, export = function() end })
        local seq = {}
        local fiber = root:use(cordis.asyncIter(function(yield)
          yield(slow(seq, "1"))
          U.sleep(50)
          yield(slow(seq, "2"))
          error(cordis.Error.new("fail"))
        end))
        U.advance(250)
        expect(fiber:await()).to.reject("fail")
        expect(seq).to.deep.equal({ "2-start", "2-end", "1-start", "1-end" })
        expect(fiber:getEffects()).to.deep.equal({})
      end)
    )

    it(
      "an awaited yielded effect joins the LIFO teardown of the component",
      U.withTimers(function(root)
        local seq = {}
        local fiber = root:use(cordis.asyncIter(function(yield, ctx)
          local e1 = ctx:effect(function()
            return function()
              seq[#seq + 1] = "1"
            end
          end, "e1")
          yield(e1:await())
          yield(slow(seq, "2"))
        end))
        cordis.await(fiber)
        expect(fiber:getEffects()).to.deep.equal({
          { label = "apply", children = { { label = "e1", children = {} } } },
        })
        local unloading = fiber:dispose()
        U.advance(100)
        cordis.await(unloading)
        expect(seq).to.deep.equal({ "2-start", "2-end", "1" })
        expect(fiber:getEffects()).to.deep.equal({})
      end)
    )

    it("component returning a same-fiber effect transfers ownership without duplicating it", function()
      local root = U.root()
      local disposer = spy.fn()
      local fiber = cordis.await(root:use(function(ctx)
        return ctx:effect(function()
          return disposer
        end, "inner")
      end))
      expect(fiber:getEffects()).to.deep.equal({
        { label = "apply", children = { { label = "inner", children = {} } } },
      })
      cordis.await(fiber:dispose())
      expect(disposer.calls).to.have.length(1)
      expect(fiber:getEffects()).to.deep.equal({})
    end)

    it(
      "Service.init iterator disposes yielded effects in LIFO order",
      U.withTimers(function(root)
        local seq = {}
        local Foo = cordis.class("Foo")
        Foo[cordis.symbols.init] = function()
          return cordis.iter(function(yield)
            yield(slow(seq, "1"))
            yield(slow(seq, "2"))
          end)()
        end
        local fiber = root:use(Foo)
        cordis.await(fiber)
        local unloading = fiber:dispose()
        U.advance(200)
        cordis.await(unloading)
        expect(seq).to.deep.equal({ "2-start", "2-end", "1-start", "1-end" })
      end)
    )
  end)

  -- upstream #466: while the old execution of a replaced fiber unloads, an
  -- access resolves through its committed view, not the incoming `inject`
  it("resolves the services of the old execution while it unloads", function()
    local root = U.root()
    root:provide("foo", 42)
    local errs = {}
    root.logger:exporter({
      levels = { default = 3 },
      export = function(msg)
        errs[#errs + 1] = msg
      end,
    })
    local values = {}
    local function old(ctx)
      values[#values + 1] = ctx.foo
      return function()
        values[#values + 1] = ctx.foo
      end
    end
    local fiber
    cordis.await(root:inject({ "foo" }, function(ctx)
      fiber = ctx:use(old)
    end))
    cordis.await(fiber)

    -- the old execution does not declare `foo`, but its parent does
    root.registry:replace(old, { inject = { "foo" }, apply = old })
    cordis.await(fiber)
    expect(errs).to.deep.equal({})
    expect(values).to.deep.equal({ 42, 42, 42 })
  end)
end)
