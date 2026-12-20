-- Library-own tests: `host.capture()`. Each case drives its own
-- reference scheduler with `contexts = true`, where tasks carry a label.
local cordis = require("cordis")
local scheduler = require("cordis.host.coroutine")
local future = require("cordis.future")
local Future = cordis.Future
local FiberState = cordis.FiberState

local function withContexts(options, body)
  local sched = scheduler.new({ contexts = true, auto = options.auto ~= false, eager = options.eager })
  local ok, err = sched.drive(function()
    future.enter(sched.host)
    body(sched, cordis.Context.new({ host = sched.host }))
  end)
  if not ok then
    error(err, 0)
  end
  if #sched.errors > 0 then
    error(sched.errors[1], 0)
  end
end

local function both(body)
  for _, eager in ipairs({ false, true }) do
    withContexts({ eager = eager }, body)
  end
end

describe("host.capture", function()
  it("runs callbacks in the context they were registered in", function()
    both(function(sched, root)
      local seen = {}
      local function record(name)
        return function()
          seen[name] = sched.context()
        end
      end
      local f, resolve = Future.withResolvers(sched.host)
      local component, disposeEffect
      local done = sched.host.latch()
      -- a tool call registers everything
      sched.spawnAs("tool", function()
        future.enter(sched.host)
        disposeEffect = root:effect(function()
          return record("disposer")
        end)
        f:next(record("reaction"))
        root:on("probe", record("listener"))
        cordis.async(record("async"))()
        component = root:use(function(ctx)
          seen.component = sched.context()
          return record("component disposer")
        end)
        done:open()
      end)
      done:wait()
      cordis.await(component)
      -- a peer request triggers everything
      local triggered = sched.host.latch()
      sched.spawnAs("peer", function()
        future.enter(sched.host)
        resolve(true)
        root:emit("probe")
        disposeEffect()
        cordis.await(component:dispose())
        triggered:open()
      end)
      triggered:wait()
      sched.host.sleep(0)
      expect(seen).to.deep.equal({
        disposer = "tool",
        reaction = "tool",
        listener = "tool",
        async = "tool",
        component = "tool",
        ["component disposer"] = "tool",
      })
    end)
  end)

  it("runs reactions of a pending Future completed elsewhere in the registrant's context", function()
    both(function(sched)
      local f, resolve = Future.withResolvers(sched.host)
      local seen = {}
      local registered = sched.host.latch()
      sched.spawnAs("tool", function()
        future.enter(sched.host)
        f:next(function(v)
          seen.next = { v, sched.context() }
        end)
        f:finally(function()
          seen.finally = sched.context()
        end)
        registered:open()
      end)
      registered:wait()
      sched.spawnAs("peer", function()
        resolve("value")
      end)
      sched.host.sleep(0)
      expect(seen).to.deep.equal({ next = { "value", "tool" }, finally = "tool" })
    end)
  end)

  it("keeps fibers loading and Futures settling while a disposer blocks natively", function()
    withContexts({ auto = false }, function(sched, root)
      local blocking = cordis.await(root:use(function()
        return function()
          sched.host.sleep(3000) -- blocks its own task, natively
        end
      end))
      local disposing = blocking:dispose()
      sched.advance(10)
      expect(blocking.state).to.equal(FiberState.UNLOADING)
      local loaded = root:use(function() end)
      local reacted
      Future.resolve(sched.host, 1):next(function(v)
        reacted = v + 1
      end)
      sched.advance(10)
      expect(loaded.state).to.equal(FiberState.ACTIVE)
      expect(reacted).to.equal(2)
      expect(blocking.state).to.equal(FiberState.UNLOADING)
      sched.advance(3000)
      cordis.await(disposing)
      expect(blocking.state).to.equal(FiberState.DISPOSED)
    end)
  end)

  it("keeps other fibers loading while a component blocks natively in apply", function()
    withContexts({ auto = false }, function(sched, root)
      local slow = root:use(function()
        sched.host.sleep(3000)
      end)
      local fast = root:use(function() end)
      sched.advance(10)
      expect(slow.state).to.equal(FiberState.LOADING)
      expect(fast.state).to.equal(FiberState.ACTIVE)
      sched.advance(3000)
      expect(slow.state).to.equal(FiberState.ACTIVE)
    end)
  end)

  it("leaves hosts without capture unchanged", function()
    local sched = scheduler.new({})
    expect(sched.host.capture).to.equal(nil)
    expect(future.capture(sched.host)).to.equal(nil)
  end)
end)

describe("host.capture with timers", function()
  it("runs timer callbacks in the context they were scheduled in", function()
    withContexts({ auto = false }, function(sched, root)
      local TimerService = require("cordis.timer").TimerService or require("cordis.timer")
      cordis.await(root:use(TimerService))
      local seen = {}
      local scheduled = sched.host.latch()
      sched.spawnAs("tool", function()
        future.enter(sched.host)
        root:timeout(function()
          seen.timeout = sched.context()
        end, 10)
        root:interval(function()
          seen.interval = seen.interval or sched.context()
        end, 10)
        scheduled:open()
      end)
      scheduled:wait()
      sched.advance(15)
      expect(seen).to.deep.equal({ timeout = "tool", interval = "tool" })
    end)
  end)
end)

describe("host.capture callback contexts", function()
  -- the terminal of a waterfall belongs to its caller
  it("runs a waterfall's terminal in the caller's context", function()
    withContexts({}, function(sched, root)
      local seen
      local registered = sched.host.latch()
      sched.spawnAs("tool", function()
        future.enter(sched.host)
        root:on("probe", function(value, nextFn)
          return nextFn()
        end)
        registered:open()
      end)
      registered:wait()
      local done = sched.host.latch()
      sched.spawnAs("peer", function()
        future.enter(sched.host)
        root:waterfall("probe", 1, function()
          seen = sched.context()
        end)
        done:open()
      end)
      done:wait()
      expect(seen).to.equal("peer")
    end)
  end)

  -- per-fiber internal/update listeners keep their registrant's context
  it("runs internal/update listeners in their registrant's context", function()
    withContexts({}, function(sched, root)
      local seen
      local fiber
      local registered = sched.host.latch()
      sched.spawnAs("tool", function()
        future.enter(sched.host)
        fiber = root:use(function(ctx)
          ctx:on("internal/update", function(_, _, nextFn)
            seen = sched.context()
            return nextFn()
          end)
        end, { n = 0 })
        cordis.await(fiber)
        registered:open()
      end)
      registered:wait()
      local done = sched.host.latch()
      sched.spawnAs("peer", function()
        future.enter(sched.host)
        cordis.await(fiber:update({ n = 1 }))
        done:open()
      end)
      done:wait()
      expect(seen).to.equal("tool")
    end)
  end)

  -- one disposer function collected from two contexts keeps both
  it("keeps each registration's context for a shared disposer", function()
    withContexts({}, function(sched, root)
      local seen = {}
      local function shared()
        seen[#seen + 1] = sched.context()
      end
      local disposers = {}
      local count = 0
      local registered = sched.host.latch()
      for _, label in ipairs({ "tool", "peer" }) do
        sched.spawnAs(label, function()
          future.enter(sched.host)
          disposers[#disposers + 1] = root:effect(function()
            return shared
          end)
          count = count + 1
          if count == 2 then
            registered:open()
          end
        end)
      end
      registered:wait()
      for _, d in ipairs(disposers) do
        d()
      end
      sched.host.sleep(0)
      table.sort(seen)
      expect(seen).to.deep.equal({ "peer", "tool" })
    end)
  end)

  -- a parallel listener blocking natively does not delay the others
  it("starts parallel listeners independently", function()
    withContexts({ auto = false }, function(sched, root)
      local second = false
      root:on("probe", function()
        sched.host.sleep(3000)
      end)
      root:on("probe", function()
        second = true
      end)
      local dispatched = root:parallel("probe")
      sched.advance(10)
      expect(second).to.equal(true)
      expect(dispatched:state()).to.equal("pending")
      sched.advance(3000)
      cordis.await(dispatched)
    end)
  end)
end)

describe("host.capture, fidelity review", function()
  -- the host reachable from a context or a Future cannot start work in the host's own
  -- context; its `spawn` runs in the caller's context
  it("never escalates through ctx.host or a Future's host", function()
    withContexts({}, function(sched, root)
      local seen = {}
      local done = sched.host.latch()
      sched.spawnAs("tool", function()
        future.enter(sched.host)
        root.host.spawn(function()
          seen.ctx = sched.context()
        end)
        local f = Future.resolve(root.host, 1)
        f._host.spawn(function()
          seen.future = sched.context()
        end)
        expect(rawequal(root.host, sched.host)).to.equal(false)
        done:open()
      end)
      done:wait()
      sched.host.sleep(0)
      expect(seen).to.deep.equal({ ctx = "tool", future = "tool" })
    end)
  end)
end)

describe("host.capture, fidelity review (public spawn)", function()
  it("cordis.future.spawn starts in the caller's context", function()
    withContexts({}, function(sched, root)
      local seen
      local done = sched.host.latch()
      sched.spawnAs("tool", function()
        future.spawn(root.host, function()
          seen = sched.context()
        end)
        done:open()
      end)
      done:wait()
      sched.host.sleep(0)
      expect(seen).to.equal("tool")
    end)
  end)
end)

describe("host.capture, cancellable apply", function()
  -- disposing a LOADING fiber cancels its apply task when the host's spawn handle can be
  -- cancelled: the rest of the component never runs, its to-be-closed values close
  it("cancels the apply task of a fiber disposed while loading", function()
    withContexts({}, function(sched, root)
      local logged = 0
      root.logger:exporter({
        levels = { default = 3 },
        export = function()
          logged = logged + 1
        end,
      })
      local gate = sched.host.latch()
      local log = {}
      local fiber = root:use(function()
        local _ <close> = setmetatable({}, {
          __close = function()
            log[#log + 1] = "closed"
          end,
        })
        log[#log + 1] = "applying"
        gate:wait()
        log[#log + 1] = "resumed"
      end)
      sched.host.sleep(0)
      expect(fiber.state).to.equal(FiberState.LOADING)
      cordis.await(fiber:dispose())
      gate:open()
      sched.host.sleep(0)
      expect(fiber.state).to.equal(FiberState.DISPOSED)
      expect(fiber.error).to.equal(nil)
      expect(logged).to.equal(0)
      expect(log).to.deep.equal({ "applying", "closed" })
    end)
  end)

  -- the apply task is closed while an effect setup is suspended: the setup
  -- never returns, but its cleanup still settles and disposes what it collected
  it("settles an effect whose setup is cancelled with the apply task", function()
    both(function(sched, root)
      local gate = sched.host.latch()
      local cleaned = 0
      local fiber = root:use(function(ctx)
        ctx:effect(cordis.iter(function(yield)
          -- a yielded disposer and a nested effect are both rolled back
          yield(function()
            cleaned = cleaned + 1
          end)
          ctx:effect(function()
            return function()
              cleaned = cleaned + 1
            end
          end)
          gate:wait()
        end))
      end)
      sched.host.sleep(0)
      expect(fiber.state).to.equal(FiberState.LOADING)
      cordis.await(fiber:dispose())
      expect(fiber.state).to.equal(FiberState.DISPOSED)
      expect(cleaned).to.equal(2)
      cordis.await(root:close())
      gate:open()
    end)
  end)

  it("preserves failure when a live fiber rejects with future.CANCELLED under capture", function()
    both(function(sched, root)
      local logged = 0
      root.logger:exporter({
        levels = { default = 3 },
        export = function()
          logged = logged + 1
        end,
      })
      local fiber = root:use(function()
        return Future.reject(sched.host, future.CANCELLED)
      end)
      local err = expect(fiber:await()).to.reject()
      expect(err).to.equal(future.CANCELLED)
      expect(fiber.state).to.equal(FiberState.FAILED)
      expect(fiber.error).to.equal(future.CANCELLED)
      expect(logged).to.equal(1)
    end)
  end)

  it("does not prematurely reject or abort apply on self-dispose inside apply", function()
    withContexts({}, function(sched, root)
      local cleaned = false
      local stateDuringSleep
      local fiber
      fiber = root:use(function(ctx)
        ctx.fiber:dispose()
        sched.host.sleep(20)
        stateDuringSleep = fiber.state
        return function()
          cleaned = true
        end
      end)
      sched.host.sleep(0)
      cordis.await(fiber:await())
      expect(stateDuringSleep).to.equal(FiberState.LOADING)
      expect(cleaned).to.equal(true)
      expect(fiber.state).to.equal(FiberState.DISPOSED)
    end)
  end)

  it("cancels LOADING child fibers injecting root-provided services on root:close()", function()
    withContexts({}, function(sched, root)
      root:provide("svc", { ok = true })
      local gate = sched.host.latch()
      local closed = false
      local child = root:inject({ "svc" }, function()
        local _ <close> = setmetatable({}, {
          __close = function()
            closed = true
          end,
        })
        gate:wait()
      end)
      sched.host.sleep(0)
      expect(child.state).to.equal(FiberState.LOADING)
      cordis.await(root:close())
      expect(closed).to.equal(true)
      expect(child.state).to.equal(FiberState.DISPOSED)
      expect(root.fiber.state).to.equal(FiberState.DISPOSED)
      gate:open()
    end)
  end)

  it("runs provider check predicates and logger exporters in their registration context", function()
    both(function(sched, root)
      local seen = {}
      local registered = sched.host.latch()
      sched.spawnAs("tool", function()
        future.enter(sched.host)
        root.logger:exporter({
          levels = { default = 3 },
          export = function(msg)
            if msg.args[1] == "probe-log" then
              seen.exporter = sched.context()
            end
          end,
        })
        root:provide("guarded", { ok = true }, function()
          seen.check = sched.context()
          return true
        end)
        registered:open()
      end)
      registered:wait()
      local done = sched.host.latch()
      sched.spawnAs("peer", function()
        future.enter(sched.host)
        root.logger:info("probe-log")
        cordis.await(root:inject({ "guarded" }, function() end))
        done:open()
      end)
      done:wait()
      expect(seen).to.deep.equal({ exporter = "tool", check = "tool" })
    end)
  end)

  -- #14: async component bodies preserve cancellation ownership
  it("cancels cordis.async, Service.init async, and asyncIter component bodies on dispose", function()
    both(function(sched, root)
      -- 1. cordis.async function component
      local gate1 = sched.host.latch()
      local log1 = {}
      local f1 = root:use(cordis.async(function()
        local _ <close> = setmetatable({}, {
          __close = function()
            log1[#log1 + 1] = "closed"
          end,
        })
        log1[#log1 + 1] = "applying"
        gate1:wait()
        log1[#log1 + 1] = "resumed"
      end))
      sched.host.sleep(0)
      expect(f1.state).to.equal(FiberState.LOADING)
      cordis.await(f1:dispose())
      gate1:open()
      sched.host.sleep(0)
      expect(f1.state).to.equal(FiberState.DISPOSED)
      expect(log1).to.deep.equal({ "applying", "closed" })

      -- 2. Service with cordis.async [Service.init]
      local gate2 = sched.host.latch()
      local log2 = {}
      local AsyncSvc = cordis.class("AsyncInitSvc", cordis.Service)
      function AsyncSvc:constructor(ctx)
        cordis.Service.constructor(self, ctx, "asyncinit")
      end
      AsyncSvc[cordis.Service.init] = cordis.async(function()
        local _ <close> = setmetatable({}, {
          __close = function()
            log2[#log2 + 1] = "closed"
          end,
        })
        log2[#log2 + 1] = "applying"
        gate2:wait()
        log2[#log2 + 1] = "resumed"
      end)
      local f2 = root:use(AsyncSvc)
      sched.host.sleep(0)
      expect(f2.state).to.equal(FiberState.LOADING)
      cordis.await(f2:dispose())
      gate2:open()
      sched.host.sleep(0)
      expect(f2.state).to.equal(FiberState.DISPOSED)
      expect(log2).to.deep.equal({ "applying", "closed" })

      -- 3. cordis.asyncIter component
      local gate3 = sched.host.latch()
      local log3 = {}
      local f3 = root:use(cordis.asyncIter(function()
        local _ <close> = setmetatable({}, {
          __close = function()
            log3[#log3 + 1] = "closed"
          end,
        })
        log3[#log3 + 1] = "applying"
        gate3:wait()
        log3[#log3 + 1] = "resumed"
      end))
      sched.host.sleep(0)
      expect(f3.state).to.equal(FiberState.LOADING)
      cordis.await(f3:dispose())
      gate3:open()
      sched.host.sleep(0)
      expect(f3.state).to.equal(FiberState.DISPOSED)
      expect(log3).to.deep.equal({ "applying", "closed" })

      -- 4. Cancellation ownership persists across fiber:update() epoch change before dispose
      local gate4 = sched.host.latch()
      local log4 = {}
      local f4 = root:use(
        cordis.async(function(_, cfg)
          local _ <close> = setmetatable({}, {
            __close = function()
              log4[#log4 + 1] = "closed:" .. cfg.v
            end,
          })
          log4[#log4 + 1] = "applying:" .. cfg.v
          gate4:wait()
          log4[#log4 + 1] = "resumed:" .. cfg.v
        end),
        { v = 1 }
      )
      sched.host.sleep(0)
      expect(f4.state).to.equal(FiberState.LOADING)
      f4:update({ v = 2 })
      cordis.await(f4:dispose())
      gate4:open()
      sched.host.sleep(0)
      expect(f4.state).to.equal(FiberState.DISPOSED)
      expect(log4).to.deep.equal({ "applying:1", "closed:1" })

      -- 5. Non-cancellable capture host (scope.spawn returns nil) keeps upstream completion
      local baseHost = sched.host
      local noCancelHost = {
        spawn = baseHost.spawn,
        latch = baseHost.latch,
        sleep = baseHost.sleep,
        now = baseHost.now,
        capture = function()
          local s = baseHost.capture()
          return {
            run = s.run,
            spawn = function(fn)
              s.spawn(fn)
              return nil
            end,
          }
        end,
      }
      local ncRoot = cordis.Context.new({ host = noCancelHost })
      local gateNc = noCancelHost.latch()
      local ncFinished = false
      local fNc = ncRoot:use(cordis.async(function()
        gateNc:wait()
        ncFinished = true
      end))
      noCancelHost.sleep(0)
      local disposingNc = fNc:dispose()
      gateNc:open()
      cordis.await(disposingNc)
      expect(ncFinished).to.equal(true)
      expect(fNc.state).to.equal(FiberState.DISPOSED)

      -- 6. Ordinary components and Service.init returning (pendingFuture, non-cancel) never treat 2nd value as cancel
      local pComp, openComp = cordis.Future.withResolvers(sched.host)
      local OrdinaryComp = function()
        return pComp, 42
      end
      local fOrd = root:use(OrdinaryComp)
      sched.host.sleep(0)
      expect(fOrd.state).to.equal(FiberState.LOADING)
      local dispOrd = fOrd:dispose()
      openComp()
      cordis.await(dispOrd)
      expect(fOrd.state).to.equal(FiberState.DISPOSED)
      expect(root.registry:has(OrdinaryComp)).to.equal(false)

      local pSvc, openSvc = cordis.Future.withResolvers(sched.host)
      local OrdSvc = cordis.class("OrdinaryInitSvc", cordis.Service)
      function OrdSvc:constructor(ctx)
        cordis.Service.constructor(self, ctx, "ordinit")
      end
      OrdSvc[cordis.Service.init] = function()
        return pSvc, function()
          error("must never be invoked as innerCancel")
        end
      end
      local fOrdSvc = root:use(OrdSvc)
      sched.host.sleep(0)
      expect(fOrdSvc.state).to.equal(FiberState.LOADING)
      local dispOrdSvc = fOrdSvc:dispose()
      openSvc()
      cordis.await(dispOrdSvc)
      expect(fOrdSvc.state).to.equal(FiberState.DISPOSED)
      expect(root.registry:has(OrdSvc)).to.equal(false)
    end)
  end)

  -- #13: queued Fiber:update() preserves originating caller execution context
  it("preserves caller execution context for queued Fiber:update() calls", function()
    both(function(sched, root)
      local gate1, open1 = cordis.Future.withResolvers(sched.host)
      local started1, markStarted1 = cordis.Future.withResolvers(sched.host)
      local contexts = {}
      local fiber = cordis.await(root:use(function(ctx)
        ctx:on(
          "internal/update",
          cordis.async(function(_, cfg)
            if cfg.v == 1 then
              markStarted1()
              gate1:await()
            end
          end)
        )
      end, { v = 0 }, {
        config = function(_, cfg, resolve)
          if cfg.v ~= 0 then
            contexts["config:" .. cfg.v] = sched.context()
          end
          return resolve(cfg)
        end,
        commit = function(_, cfg)
          contexts["commit:" .. cfg.v] = sched.context()
        end,
      }))

      local u1, u2
      local done1 = sched.host.latch()
      sched.spawnAs("caller1", function()
        future.enter(sched.host)
        u1 = fiber:update({ v = 1 })
        done1:open()
      end)
      done1:wait()
      started1:await()

      local done2 = sched.host.latch()
      sched.spawnAs("caller2", function()
        future.enter(sched.host)
        u2 = fiber:update({ v = 2 })
        done2:open()
      end)
      done2:wait()

      open1()
      cordis.Future.all(sched.host, { u1, u2 }):await()
      expect(contexts).to.deep.equal({
        ["config:1"] = "caller1",
        ["commit:1"] = "caller1",
        ["config:2"] = "caller2",
        ["commit:2"] = "caller2",
      })
    end)
  end)

  -- #15: Fiber:leak preserves raw disposer identity under host.capture()
  it("preserves raw disposer identity for Fiber:leak() under capture", function()
    both(function(sched, root)
      local seen = {}
      local function rawDispose()
        seen[#seen + 1] = sched.context()
      end
      local source, target
      local ready = sched.host.latch()
      local count = 0
      sched.spawnAs("tool", function()
        future.enter(sched.host)
        source = root:use(function()
          return rawDispose
        end)
        count = count + 1
        if count == 2 then
          ready:open()
        end
      end)
      sched.spawnAs("peer", function()
        future.enter(sched.host)
        target = root:use(function() end)
        count = count + 1
        if count == 2 then
          ready:open()
        end
      end)
      ready:wait()
      cordis.await(source)
      cordis.await(target)

      expect(source:leak(rawDispose)).to.equal(true)
      expect(source:leak(rawDispose)).to.equal(false)
      local adopted = sched.host.latch()
      sched.spawnAs("peer", function()
        future.enter(sched.host)
        target.ctx:effect(function()
          return rawDispose
        end)
        adopted:open()
      end)
      adopted:wait()
      cordis.await(source:dispose())
      expect(seen).to.deep.equal({})
      cordis.await(target:dispose())
      expect(seen).to.deep.equal({ "peer" })
    end)
  end)

  -- #17: skip unregistered log exporters while keeping execution contexts
  it("skips exporters unregistered mid-dispatch while preserving captured contexts for remaining ones", function()
    both(function(sched, root)
      root.logger.exporters:clear()
      local seen = {}
      local disposeSecond
      local ready = sched.host.latch()
      local count = 0
      local function reg(label, exp)
        sched.spawnAs(label, function()
          future.enter(sched.host)
          local d = root.logger:exporter(exp)
          if label == "exp2" then
            disposeSecond = d
          end
          count = count + 1
          if count == 3 then
            ready:open()
          end
        end)
      end
      reg("exp1", {
        levels = { default = 3 },
        export = function()
          seen[#seen + 1] = "exp1:" .. sched.context()
          if disposeSecond then
            disposeSecond()
            disposeSecond = nil
          end
        end,
      })
      reg("exp2", {
        levels = { default = 3 },
        export = function()
          seen[#seen + 1] = "exp2:" .. sched.context()
        end,
      })
      reg("exp3", {
        levels = { default = 3 },
        export = function()
          seen[#seen + 1] = "exp3:" .. sched.context()
        end,
      })
      ready:wait()
      root.logger:info("check")
      expect(seen).to.deep.equal({ "exp1:exp1", "exp3:exp3" })
    end)
  end)

  describe("lifecycle coverage under capture", function()
    local function waitActive(root, fiber)
      if fiber.state == FiberState.ACTIVE then
        return
      end
      local latch = root.host.latch()
      local dispose
      dispose = root:on("internal/status", function(f)
        if f == fiber and f.state == FiberState.ACTIVE then
          dispose()
          latch:open()
        end
      end)
      if fiber.state == FiberState.ACTIVE then
        dispose()
        return
      end
      latch:wait()
    end

    it("applies a consumer config update after its injected provider reloads under capture", function()
      both(function(_, root)
        local applied = {}
        local Provider = cordis.class("CaptureProvider", cordis.Service)
        function Provider:constructor(ctx, config)
          cordis.Service.constructor(self, ctx, "provider")
          self.value = config.value
        end

        local Consumer = {
          inject = { "provider" },
          apply = function(ctx, config)
            applied[#applied + 1] = { ctx.provider.value, config.mode }
          end,
        }

        local provider = root:use(Provider, { value = 1 })
        local consumer = root:use(Consumer, { mode = "old" })
        waitActive(root, provider)
        waitActive(root, consumer)

        provider:update({ value = 2 })
        consumer:update({ mode = "new" })
        cordis.await(provider)
        waitActive(root, consumer)

        expect(applied).to.deep.equal({
          { 1, "old" },
          { 2, "new" },
        })
        expect(consumer.state).to.equal(FiberState.ACTIVE)
      end)
    end)

    it("retains transitive dependencies while a draining consumer finishes under capture", function()
      both(function(sched, root)
        local timeline = {}
        local closed = false
        local gate, openGate = Future.withResolvers(sched.host)

        local Provider = cordis.class("CaptureTransitiveProvider", cordis.Service)
        function Provider:constructor(ctx)
          cordis.Service.constructor(self, ctx, "foo")
        end
        function Provider:read()
          timeline[#timeline + 1] = "consumer read: " .. (closed and "closed" or "open")
        end
        Provider[cordis.Service.init] = function()
          return function()
            closed = true
            timeline[#timeline + 1] = "provider closed"
          end
        end

        local fibers = {}
        local owner = cordis.await(root:use(function(ctx)
          fibers[1] = ctx:use(Provider)
          fibers[2] = ctx:inject({ "foo" }, function(inner)
            inner:provide("bar", {})
            return function()
              inner.foo:read()
            end
          end)
          fibers[3] = ctx:inject({ "bar" }, function()
            return cordis.async(function()
              timeline[#timeline + 1] = "consumer draining"
              gate:await()
              timeline[#timeline + 1] = "consumer finished"
            end)
          end)
        end))

        for _, f in ipairs(fibers) do
          waitActive(root, f)
        end

        local disposing = owner:dispose()
        sched.host.sleep(0)
        local closedDuringDrain = closed
        openGate()
        cordis.await(disposing)

        expect(closedDuringDrain).to.equal(false)
        expect(timeline).to.deep.equal({
          "consumer draining",
          "consumer finished",
          "consumer read: open",
          "provider closed",
        })
      end)
    end)
  end)
end)
