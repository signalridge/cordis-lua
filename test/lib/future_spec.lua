-- Library-own tests: Future (no upstream counterpart).
local U = require("kit.util")
local spy = require("kit.spy")
local F = require("cordis.future")
local Future = F.Future

describe("Future", function()
  it("resolves and chains through next", function()
    local f, resolve = Future.withResolvers(U.host())
    local g = f:next(function(v)
      return v + 1
    end):next(function(v)
      return v * 2
    end)
    resolve(1)
    expect(g:await()).to.equal(4)
  end)

  it("rejects and propagates to catch", function()
    local f = Future.new(U.host(), function()
      error({ message = "boom" })
    end)
    local seen
    local g = f:next(function()
      return "unreachable"
    end):catch(function(e)
      seen = e.message
      return "recovered"
    end)
    expect(g:await()).to.equal("recovered")
    expect(seen).to.equal("boom")
  end)

  it("await raises the rejection reason", function()
    local f = Future.reject(U.host(), "bad")
    expect(f).to.reject("bad")
  end)

  it("reactions never run synchronously", function()
    local cb = spy.fn()
    local f = Future.resolve(U.host(), 1)
    f:next(cb)
    expect(cb).to.have.been.called(0)
    U.sleep(0)
    expect(cb).to.have.been.called(1)
  end)

  it("adopts a returned future", function()
    local inner, resolve = Future.withResolvers(U.host())
    local outer = Future.resolve(U.host(), 0):next(function()
      return inner
    end)
    U.sleep(0)
    expect(outer:state()).to.equal("pending")
    resolve("x")
    expect(outer:await()).to.equal("x")
  end)

  it("finally runs on both outcomes and keeps the value", function()
    local cb = spy.fn()
    expect(Future.resolve(U.host(), 3):finally(cb):await()).to.equal(3)
    expect(Future.reject(U.host(), "e"):finally(cb)).to.reject("e")
    expect(cb).to.have.been.called(2)
  end)

  it("all collects in order and fails fast", function()
    local host = U.host()
    local a, ra = Future.withResolvers(host)
    local b, rb = Future.withResolvers(host)
    local all = Future.all(host, { a, b, 3 })
    rb(2)
    ra(1)
    expect(all:await()).to.deep.equal({ 1, 2, 3 })
    expect(Future.all(host, { Future.reject(host, "x"), a })).to.reject("x")
    expect(Future.all(host, {}):await()).to.deep.equal({})
  end)

  it("allSettled reports every outcome", function()
    local host = U.host()
    local r = Future.allSettled(host, { Future.resolve(host, 1), Future.reject(host, "e") }):await()
    expect(r).to.deep.equal({ { status = "fulfilled", value = 1 }, { status = "rejected", reason = "e" } })
  end)

  it("await on a settled future returns immediately", function()
    -- "immediately" is checked on the virtual clock
    U.requires("virtual time")
    local host = U.host()
    local f = Future.resolve(host, 7)
    local t0 = host.now()
    expect(f:await()).to.equal(7)
    expect(f:await()).to.equal(7)
    expect(host.now()).to.equal(t0)
  end)

  it("async runs in a task and returns a future", function()
    local fn = F.async(function(a, b)
      U.sleep(10)
      return a + b
    end)
    local f = fn(1, 2)
    expect(f:state()).to.equal("pending")
    expect(f:await()).to.equal(3)
    local bad = F.async(function()
      error("nope", 0)
    end)
    expect(bad()).to.reject("nope")
  end)

  it("tick yields until queued jobs ran, on both spawn modes", function()
    local cb = spy.fn()
    Future.resolve(U.host(), 1):next(cb)
    F.tick(U.host())
    expect(cb).to.have.been.called(1)
  end)

  it("a job that awaits does not starve later jobs", function()
    local host = U.host()
    local gate, open = Future.withResolvers(host)
    local order = {}
    Future.resolve(host):next(function()
      gate:await()
      order[#order + 1] = "first"
    end)
    Future.resolve(host):next(function()
      order[#order + 1] = "second"
      open()
    end)
    U.sleep(0)
    expect(order).to.deep.equal({ "second", "first" })
  end)
end)

describe("Future regressions", function()
  it("catch does not run on fulfillment", function()
    local cb = spy.fn()
    expect(Future.resolve(U.host(), 1):catch(cb):await()).to.equal(1)
    expect(cb).to.have.been.called(0)
  end)

  it(
    "runSync preserves interior/trailing nils, multiple returns, and AsyncFunction across scope and nil scope",
    function()
      local host = U.host()
      local seenArgs
      local function probe(...)
        seenArgs = table.pack(...)
        return nil, "mid", nil
      end

      local r1 = table.pack(F.runSync(host, nil, probe, nil, "x", nil))
      expect(seenArgs.n).to.equal(3)
      expect(seenArgs[1]).to.equal(nil)
      expect(seenArgs[2]).to.equal("x")
      expect(seenArgs[3]).to.equal(nil)
      expect(r1.n).to.equal(3)
      expect(r1[1]).to.equal(nil)
      expect(r1[2]).to.equal("mid")
      expect(r1[3]).to.equal(nil)

      local ranInScope = false
      local scope = {
        run = function(fn, ...)
          ranInScope = true
          return fn(...)
        end,
        spawn = function(fn)
          host.spawn(fn)
        end,
      }
      local r2 = table.pack(F.runSync(host, scope, probe, nil, "y", nil))
      expect(ranInScope).to.equal(true)
      expect(seenArgs.n).to.equal(3)
      expect(seenArgs[1]).to.equal(nil)
      expect(seenArgs[2]).to.equal("y")
      expect(seenArgs[3]).to.equal(nil)
      expect(r2.n).to.equal(3)
      expect(r2[1]).to.equal(nil)
      expect(r2[2]).to.equal("mid")
      expect(r2[3]).to.equal(nil)

      local afn = F.async(function(...)
        local p = table.pack(...)
        return p.n
      end)
      expect(F.runSync(host, scope, afn, nil, 1, nil):await()).to.equal(3)
    end
  )

  it("does not re-adopt already-fulfilled fiber thenables in catch/finally and supports finally(nil)", function()
    local cordis = require("cordis")
    local root = cordis.Context.new({ host = U.host() })
    local fail = false
    local fiber = cordis.await(root:use(function()
      if fail then
        error(cordis.Error.new("reload boom"))
      end
    end))
    local settled = fiber:await()
    expect(settled:await()).to.equal(fiber)

    fail = true
    local failingRestart = fiber:restart()
    local caught = false
    expect(settled
      :catch(function()
        caught = true
      end)
      :await()).to.equal(fiber)
    expect(caught).to.equal(false)

    local ranFinally = false
    expect(settled
      :finally(function()
        ranFinally = true
      end)
      :await()).to.equal(fiber)
    expect(ranFinally).to.equal(true)
    expect(settled:finally(nil):await()).to.equal(fiber)
    expect(Future.reject(U.host(), "rej"):finally(nil)).to.reject("rej")
    expect(failingRestart).to.reject("reload boom")
  end)

  it("shares one FIFO job queue between raw host and context facades", function()
    local cordis = require("cordis")
    local raw = U.host()
    local root1 = cordis.Context.new({ host = raw })
    local root2 = cordis.Context.new({ host = raw })
    local order = {}
    Future.resolve(root1.host, 1):next(function()
      order[#order + 1] = "facade-1"
    end)
    Future.resolve(raw, 1):next(function()
      order[#order + 1] = "raw-1"
    end)
    Future.resolve(root2.host, 1):next(function()
      order[#order + 1] = "facade-2"
    end)
    F.tick(raw)
    expect(order).to.deep.equal({ "facade-1", "raw-1", "facade-2" })
  end)

  it("stores single reactions without a _reactions array and releases Future.all results on early rejection", function()
    local host = U.host()
    local p, res = Future.withResolvers(host)
    local derived = p:next(function(v)
      return v + 1
    end)
    expect(p._reactions).to.equal(nil)
    expect(derived._reactions).to.equal(nil)
    res(41)
    expect(derived:await()).to.equal(42)

    -- Catch-only on fulfilled future must not fire onRejected
    local rejCalled = false
    expect(Future.resolve(host, "ok")
      :catch(function()
        rejCalled = true
      end)
      :await()).to.equal("ok")
    expect(rejCalled).to.equal(false)

    -- Future.all releases partial result tables immediately on rejection while another member stays pending
    local f1, r1 = Future.withResolvers(host)
    local f2, _, rej2 = Future.withResolvers(host)
    local f3, r3 = Future.withResolvers(host)
    local big = { payload = "large" }
    local weak = setmetatable({ ref = big }, { __mode = "v" })
    r1(big)
    big = nil

    local all = Future.all(host, { f1, f2, f3 })
    f1, r1 = nil, nil
    rej2("boom")
    expect(all).to.reject("boom")
    for _ = 1, 3 do
      collectgarbage("collect")
    end
    expect(weak.ref).to.equal(nil)
    r3("late")
    U.sleep(0)
  end)

  it("detects wait cycles across single-reaction next() chains", function()
    local host = U.host()
    local gate = Future.withResolvers(host)
    local holder = {}
    local task = F.async(function()
      return holder.derived:await()
    end)
    holder.derived = gate
      :next(function()
        return 1
      end)
      :next(function()
        return 2
      end)
    local f = task()
    F.addWaitDep(gate, f)
    -- a generic cycle (no `_waitCycleErr`) gets a neutral message
    expect(f).to.reject("cannot await a future that waits on the awaiting task")
  end)

  it("preserves wait-dep tracking when a reaction resolves to an eager __future thenable", function()
    U.requires("reference scheduler")
    local sched = require("cordis.host.coroutine").new({ eager = true })
    local ok, err = sched.drive(function()
      local host = sched.host
      F.enter(host)
      local gate = Future.withResolvers(host)
      local outer
      local thenable = setmetatable({}, {
        __future = function()
          local innerFut = F.async(function()
            return gate:await()
          end)()
          F.addWaitDep(gate, outer)
          return innerFut
        end,
      })
      outer = Future.resolve(host, nil):next(function()
        return thenable
      end)
      outer:await()
    end)
    expect(ok).to.equal(false)
    expect(tostring(err):find("cannot await", 1, true) ~= nil).to.equal(true)
  end)

  it("uses rawequal for WAITER/ADOPT sentinels without invoking __eq (#19, #35)", function()
    U.requires("reference scheduler")
    local eqCalls = 0
    local cb = setmetatable({}, {
      __call = function(_, v)
        return v * 10
      end,
      __eq = function()
        eqCalls = eqCalls + 1
        return true
      end,
    })

    local sched = require("cordis.host.coroutine").new({ eager = true, contexts = true })
    local ok, err = sched.drive(function()
      local scope = sched.host.capture()
      local customHost = {
        spawn = sched.host.spawn,
        latch = function()
          local inner = sched.host.latch()
          return setmetatable({
            open = function(_, ...)
              return inner:open(...)
            end,
            wait = function(_, ...)
              return inner:wait(...)
            end,
          }, {
            __eq = function()
              eqCalls = eqCalls + 1
              return true
            end,
          })
        end,
      }

      -- Single-reaction dispatchReaction
      local p1, r1 = Future.withResolvers(customHost)
      local d1 = p1:next(cb)
      r1(3)
      expect(d1:await()).to.equal(30)
      expect(eqCalls).to.equal(0)

      -- Single-slot waiter cancellation with __eq latch
      local p2 = Future.withResolvers(customHost)
      local hSingle = scope.spawn(function()
        p2:await()
      end)
      hSingle.cancel()
      expect(p2._r1).to.equal(nil)
      expect(eqCalls).to.equal(0)

      -- Multi-reaction dispatchReaction + waiter cancellation with __eq latch
      local p3, r3 = Future.withResolvers(customHost)
      local hHead = scope.spawn(function()
        p3:await()
      end)
      local d3 = p3:next(cb)
      hHead.cancel()
      expect(eqCalls).to.equal(0)
      r3(4)
      expect(d3:await()).to.equal(40)
      expect(eqCalls).to.equal(0)
    end)
    expect(ok).to.equal(true, err)
  end)

  it("compacts cancelled await waiters and clears empty _reactions while preserving FIFO (#35)", function()
    U.requires("reference scheduler")
    local sched = require("cordis.host.coroutine").new({ eager = true, contexts = true })
    local ok, err = sched.drive(function()
      local host = sched.host
      local scope = host.capture()

      -- 1. 1 live next() + 100 await()/cancel cycles keeps _reactions.n bounded
      local p1, r1 = Future.withResolvers(host)
      local d1 = p1:next(function(v)
        return v + 1
      end)
      for _ = 1, 100 do
        local h = scope.spawn(function()
          p1:await()
        end)
        h.cancel()
      end
      expect(p1._reactions ~= nil).to.equal(true)
      expect(p1._reactions.live).to.equal(1)
      expect(p1._reactions.n <= 4).to.equal(true)
      r1(41)
      expect(d1:await()).to.equal(42)

      -- 2. Cancelling all overlapping waiters clears _reactions completely
      local p2 = Future.withResolvers(host)
      local h1 = scope.spawn(function()
        p2:await()
      end)
      local h2 = scope.spawn(function()
        p2:await()
      end)
      expect(p2._reactions.live).to.equal(2)
      h1.cancel()
      h2.cancel()
      expect(p2._reactions).to.equal(nil)
      expect(p2._r1).to.equal(nil)

      -- 3. Leading/middle-hole compaction bounds _reactions.n and preserves FIFO order
      local p3, r3 = Future.withResolvers(host)
      local handles = {}
      for i = 1, 20 do
        handles[i] = scope.spawn(function()
          p3:await()
        end)
      end
      local order = {}
      local dFirst = p3:next(function()
        order[#order + 1] = "first"
      end)
      local dSecond = p3:next(function()
        order[#order + 1] = "second"
      end)
      for i = 1, 20 do
        handles[i].cancel()
      end
      expect(p3._reactions.live).to.equal(2)
      expect(p3._reactions.n <= 8).to.equal(true)
      r3("go")
      dFirst:await()
      dSecond:await()
      expect(order).to.deep.equal({ "first", "second" })
    end)
    expect(ok).to.equal(true, err)
  end)

  it("treats non-callable handlers in next, catch, and finally as absent", function()
    local host = U.host()
    local reason = { tag = "reason" }

    expect(Future.resolve(host, 1):next(false):await()).to.equal(1)
    expect(Future.resolve(host, 2):next(123, false):await()).to.equal(2)
    expect(Future.resolve(host, 3):_next(false, {}):await()).to.equal(3)

    local okCatch, errCatch = pcall(function()
      Future.reject(host, reason):catch(false):await()
    end)
    expect(okCatch).to.equal(false)
    expect(rawequal(errCatch, reason)).to.equal(true)

    local okNextRej, errNextRej = pcall(function()
      Future.reject(host, reason):next(nil, "nope"):await()
    end)
    expect(okNextRej).to.equal(false)
    expect(rawequal(errNextRej, reason)).to.equal(true)

    expect(Future.resolve(host, 4):finally(false):await()).to.equal(4)
    local okFinRej, errFinRej = pcall(function()
      Future.reject(host, reason):finally(false):await()
    end)
    expect(okFinRej).to.equal(false)
    expect(rawequal(errFinRej, reason)).to.equal(true)

    local calls = 0
    local callable = setmetatable({}, {
      __call = function(_, v)
        calls = calls + 1
        return v + 10
      end,
    })
    local finCalls = 0
    local finCallable = setmetatable({}, {
      __call = function()
        finCalls = finCalls + 1
      end,
    })
    expect(Future.resolve(host, 5):next(callable):finally(finCallable):await()).to.equal(15)
    expect(calls).to.equal(1)
    expect(finCalls).to.equal(1)
  end)

  it("passes rejections through non-callable onRejected handlers unchanged", function()
    local host = U.host()
    local symbols = require("cordis.symbols")
    local err = { code = "orig" }

    for _, bad in ipairs({ {}, symbols.symbols.effect, false, 42 }) do
      local f = Future.reject(host, err):_next(nil, bad)
      local box = f:next(function()
        return { unexpected = true }
      end, function(e)
        return { captured = e }
      end):await()
      expect(box.captured).to.equal(err)
    end

    local cErr = { code = "catch" }
    local cBox = Future.reject(host, cErr)
      :catch(false)
      :next(function()
        return { unexpected = true }
      end, function(e)
        return { captured = e }
      end)
      :await()
    expect(cBox.captured).to.equal(cErr)
  end)

  local function expectNonCallableHandler(host, h, err)
    expect(Future.resolve(host, 9):next(h):await()).to.equal(9)
    local box = Future.reject(host, err)
      :catch(h)
      :next(function()
        return { unexpected = true }
      end, function(e)
        return { captured = e }
      end)
      :await()
    expect(box.captured).to.equal(err)
  end

  it("classifies non-callable __call, proto objects, and debug-absent fallback consistently", function()
    local host = U.host()
    local proto = require("cordis.proto")

    local err = { code = "keep" }
    local disabled = setmetatable({}, { __call = false })
    local inherited = proto.create(disabled)
    local disabledProxy = proto.proxy(disabled, {})

    for _, h in ipairs({ disabled, inherited, disabledProxy }) do
      expectNonCallableHandler(host, h, err)
    end

    local applyProxy = proto.proxy({}, {
      apply = function(_, _, v)
        return v + 10
      end,
    })
    expect(Future.resolve(host, 4):next(applyProxy):await()).to.equal(14)

    -- Deep acyclic proxy chain (> 16 hops) remains callable, while cyclic __call is rejected.
    local plainCallable = setmetatable({}, {
      __call = function(_, v)
        return v * 3
      end,
    })
    local deep = plainCallable
    for _ = 1, 20 do
      deep = proto.proxy(deep, {})
    end
    expect(proto.callable(deep)).to.equal(true)
    expect(proto.apply(deep, deep, 7)).to.equal(21)
    expect(Future.resolve(host, 7):next(deep):await()).to.equal(21)

    local cyclic = {}
    setmetatable(cyclic, { __call = cyclic })
    expect(proto.callable(cyclic)).to.equal(false)
    expect(Future.resolve(host, 7):next(cyclic):await()).to.equal(7)

    -- Invalid truthy apply traps are treated identically as non-callable instead of falling back to target.
    local badTrap = proto.proxy(plainCallable, { apply = 123 })
    expect(proto.callable(badTrap)).to.equal(false)
    expect(Future.resolve(host, 7):next(badTrap):await()).to.equal(7)
    expectNonCallableHandler(host, badTrap, err)

    -- Contract check: proto.callable matches proto.apply behavior on callable vs non-callable objects.
    expect(proto.callable(applyProxy)).to.equal(true)
    expect(select(1, pcall(proto.apply, applyProxy, applyProxy, 4))).to.equal(true)
    expect(proto.callable(disabledProxy)).to.equal(false)
    expect(select(1, pcall(proto.apply, disabledProxy, disabledProxy, 4))).to.equal(false)

    -- Fallback when debug is unavailable falls back to getmetatable() guard inspection.
    local protectedStr = setmetatable({}, {
      __metatable = "locked",
      __call = function(_, v)
        return v * 3
      end,
    })
    local misleading = setmetatable({}, {
      __metatable = {
        __call = function()
          return 999
        end,
      },
    })
    local savedDebug = _G.debug
    local okFallback, fallbackErr = pcall(function()
      _G.debug = nil
      expect(proto.callable(protectedStr)).to.equal(false)
      expect(proto.callable(misleading)).to.equal(true)
      expect(Future.resolve(host, 7):next(protectedStr):await()).to.equal(7)
      expect(proto.apply(misleading, misleading, 7)).to.equal(999)
      local rejected = Future.resolve(host, 7)
        :next(misleading)
        :next(function()
          return false
        end, function()
          return true
        end)
        :await()
      expect(rejected).to.equal(true)
    end)
    _G.debug = savedDebug
    assert(okFallback, fallbackErr)

    -- Proxy handler trap lookup happens inside the settled reaction, at most once, only for the taken branch.
    local boom = { code = "trap-getter" }
    local trapLookups = 0
    local throwingTrap = proto.proxy(
      {},
      setmetatable({}, {
        __index = function(_, k)
          if k == "apply" then
            trapLookups = trapLookups + 1
            error(boom, 0)
          end
        end,
      })
    )
    local ignored = Future.resolve(host, 11):next(nil, throwingTrap):await()
    expect(ignored).to.equal(11)
    expect(trapLookups).to.equal(0)

    local pending, resolvePending = Future.withResolvers(host)
    local throwingNext = pending:next(throwingTrap)
    expect(trapLookups).to.equal(0)
    resolvePending(1)
    local nextBox = throwingNext
      :next(function()
        return { unexpected = true }
      end, function(e)
        return { captured = e }
      end)
      :await()
    expect(trapLookups).to.equal(1)
    expect(nextBox.captured).to.equal(boom)

    trapLookups = 0
    local finPending, resolveFin = Future.withResolvers(host)
    local throwingFin = finPending:finally(throwingTrap)
    expect(trapLookups).to.equal(0)
    resolveFin(2)
    local finBox = throwingFin
      :next(function()
        return { unexpected = true }
      end, function(e)
        return { captured = e }
      end)
      :await()
    expect(trapLookups).to.equal(1)
    expect(finBox.captured).to.equal(boom)

    local dynLookups = 0
    local dynTrap = proto.proxy(
      {},
      setmetatable({}, {
        __index = function(_, k)
          if k == "apply" then
            dynLookups = dynLookups + 1
            return function(_, _, v)
              return v * 5
            end
          end
        end,
      })
    )
    local dynPending, resolveDyn = Future.withResolvers(host)
    local dynNext = dynPending:next(dynTrap)
    expect(dynLookups).to.equal(0)
    resolveDyn(6)
    expect(dynNext:await()).to.equal(30)
    expect(dynLookups).to.equal(1)
  end)

  it("classifies protected and primitive metatables with the debug library", function()
    U.requires("debug")
    if type(debug.getmetatable) ~= "function" or type(debug.setmetatable) ~= "function" then
      U.skip("needs debug metatable helpers")
    end
    local host = U.host()
    local proto = require("cordis.proto")

    local protectedStr = setmetatable({}, {
      __metatable = "locked",
      __call = function(_, v)
        return v * 3
      end,
    })
    expect(Future.resolve(host, 7):next(protectedStr):await()).to.equal(21)

    local protectedTbl = setmetatable({}, {
      __metatable = {},
      __call = function(_, v)
        return v * 3
      end,
    })
    expect(Future.resolve(host, 7):next(protectedTbl):await()).to.equal(21)

    local decoyCalls = 0
    local misleading = setmetatable({}, {
      __metatable = {
        __call = function()
          decoyCalls = decoyCalls + 1
          return 999
        end,
      },
    })
    expect(Future.resolve(host, 7):next(misleading):await()).to.equal(7)
    expect(decoyCalls).to.equal(0)

    local err = { code = "keep" }
    expectNonCallableHandler(host, misleading, err)

    local callableProxy = proto.proxy(protectedTbl, {})
    expect(Future.resolve(host, 4):next(callableProxy):await()).to.equal(12)

    -- Deep acyclic proxy chain (> 16 hops) over protected-metatable target remains callable.
    local deep = protectedTbl
    for _ = 1, 20 do
      deep = proto.proxy(deep, {})
    end
    expect(proto.callable(deep)).to.equal(true)
    expect(proto.apply(deep, deep, 7)).to.equal(21)
    expect(Future.resolve(host, 7):next(deep):await()).to.equal(21)

    -- A protection marker referencing symbols._Symbol must not spoof symbols.isSymbol().
    local symbols = require("cordis.symbols")
    local symbolSpoof = setmetatable({}, {
      __metatable = symbols._Symbol,
      __call = function(_, v)
        return v * 3
      end,
    })
    expect(symbols.isSymbol(symbolSpoof)).to.equal(false)
    expect(proto.callable(symbolSpoof)).to.equal(true)
    expect(Future.resolve(host, 7):next(symbolSpoof):await()).to.equal(21)

    -- Invalid truthy apply traps are treated identically as non-callable instead of falling back to target.
    local badTrap = proto.proxy(protectedTbl, { apply = 123 })
    expect(proto.callable(badTrap)).to.equal(false)
    expect(Future.resolve(host, 7):next(badTrap):await()).to.equal(7)
    expectNonCallableHandler(host, badTrap, err)

    -- Primitive-type callable metatable and proxy wrapping it remain callable.
    local savedNumMt = debug.getmetatable(0)
    local okNum, numErr = pcall(function()
      debug.setmetatable(0, {
        __call = function(_, v)
          return v * 3
        end,
      })
      local numProxy = proto.proxy(0, {})
      expect(proto.callable(0)).to.equal(true)
      expect(proto.callable(numProxy)).to.equal(true)
      expect(proto.apply(numProxy, numProxy, 7)).to.equal(21)
      expect(Future.resolve(host, 7):next(numProxy):await()).to.equal(21)
    end)
    debug.setmetatable(0, savedNumMt)
    assert(okNum, numErr)

    -- Explicit apply = false falls back to the callable target.
    local falseTrap = proto.proxy(protectedTbl, { apply = false })
    expect(proto.callable(falseTrap)).to.equal(true)
    expect(Future.resolve(host, 7):next(falseTrap):await()).to.equal(21)

    -- NaN as a callable proxy target uses numeric metatable cleanly.
    do
      local savedNumMt2 = debug.getmetatable(0)
      local okNan, nanErr = pcall(function()
        local finNan = 0
        debug.setmetatable(0, {
          __call = function(_, v)
            if v == nil then
              finNan = finNan + 1
              return nil
            end
            return v * 3
          end,
        })
        local nanProxy = proto.proxy(0 / 0, {})
        expect(proto.callable(nanProxy)).to.equal(true)
        expect(proto.apply(nanProxy, nanProxy, 7)).to.equal(21)
        expect(Future.resolve(host, 7):next(nanProxy):await()).to.equal(21)
        expect(Future.resolve(host, 7):finally(nanProxy):await()).to.equal(7)
        expect(finNan).to.equal(1)
      end)
      debug.setmetatable(0, savedNumMt2)
      assert(okNan, nanErr)
    end

    -- Callable `false` used as a __call metamethod works across proto & Future.
    do
      local savedBoolMt = debug.getmetatable(false)
      local okBool, boolErr = pcall(function()
        local calls = 0
        debug.setmetatable(false, {
          __call = function(_, _, v)
            calls = calls + 1
            return type(v) == "number" and v * 3 or calls
          end,
        })
        local falseCallable = setmetatable({}, { __call = false })
        expect(proto.callable(falseCallable)).to.equal(true)
        expect(proto._resolveCallable(falseCallable) ~= nil).to.equal(true)
        expect(proto.apply(falseCallable, falseCallable, 7)).to.equal(21)
        expect(Future.resolve(host, 7):next(falseCallable):await()).to.equal(21)
        expect(Future.resolve(host, 9):finally(falseCallable):await()).to.equal(9)
        expect(calls).to.equal(3)

        -- Negative checks while false metatable is callable: unrelated non-callables stay non-callable.
        local plain = {}
        expect(proto.callable(plain)).to.equal(false)
        expect(proto.callable(17)).to.equal(false)
        expect(select(1, pcall(proto.apply, plain, plain, 7))).to.equal(false)
        expect(select(1, pcall(proto.apply, 17, 17, 7))).to.equal(false)

        -- Dynamic trap inside a false-valued __call chain resolves only once per Future step / apply.
        local trapLookups = 0
        local dynBoolTrap = proto.proxy(
          {},
          setmetatable({}, {
            __index = function(_, k)
              if k == "apply" then
                trapLookups = trapLookups + 1
                return function(_, _, _, _, v)
                  return v + 1
                end
              end
            end,
          })
        )
        debug.setmetatable(false, { __call = dynBoolTrap })
        expect(Future.resolve(host, 7):next(falseCallable):await()).to.equal(8)
        expect(trapLookups).to.equal(1)
        expect(proto.apply(falseCallable, falseCallable, 7)).to.equal(8)
        expect(trapLookups).to.equal(2)
      end)
      debug.setmetatable(false, savedBoolMt)
      assert(okBool, boolErr)
    end
  end)

  it("runs dynamic apply traps in captured scope and adopts spawned __future values once", function()
    U.requires("reference scheduler")
    local host = U.host()
    local proto = require("cordis.proto")

    -- Context-enabled scheduling (both deferred & eager): dynamic apply lookup runs in captured
    -- scope and nonblockingly, and spawned __future values are adopted at most once.
    for _, eagerMode in ipairs({ false, true }) do
      local sched = require("cordis.host.coroutine").new({ auto = true, contexts = true, eager = eagerMode })
      local chost = sched.host
      local seenCtx, seenCatchCtx
      local r1, r2, r3
      local okCtx, errCtx = pcall(function()
        F.enter(chost)
        local p1, res1 = Future.withResolvers(chost)
        local p2, _, rej2 = Future.withResolvers(chost)
        local ctxTrap = proto.proxy(
          {},
          setmetatable({}, {
            __index = function(_, k)
              if k == "apply" then
                seenCtx = sched.context()
                return function(_, _, v)
                  return v + 2
                end
              end
            end,
          })
        )
        local catchTrap = proto.proxy(
          {},
          setmetatable({}, {
            __index = function(_, k)
              if k == "apply" then
                seenCatchCtx = sched.context()
                return function(_, _, e)
                  return e .. ":ok"
                end
              end
            end,
          })
        )
        local gate = chost.latch()
        local p3, res3 = Future.withResolvers(chost)
        local blockingTrap = proto.proxy(
          {},
          setmetatable({}, {
            __index = function(_, k)
              if k == "apply" then
                gate:wait()
                return function(_, _, v)
                  return v + 1
                end
              end
            end,
          })
        )
        local okDrive, driveErr = sched.drive(function()
          local subReady = chost.latch()
          sched.spawnAs("subscriber", function()
            r1 = p1:next(ctxTrap)
            r2 = p2:catch(catchTrap)
            r3 = p3:next(blockingTrap)
            p3:_next(function()
              gate:open()
            end)
            subReady:open()
          end)
          subReady:wait()
          res1(10)
          rej2("e")
          res3(7)
          expect(r1:await()).to.equal(12)
          expect(r2:await()).to.equal("e:ok")
          expect(r3:await()).to.equal(8)

          local futureCalls = 0
          local thenable = setmetatable({}, {
            __future = function(self)
              futureCalls = futureCalls + 1
              local fut = Future.withResolvers(chost)
              F.fulfill(fut, futureCalls == 1 and self or 99)
              return fut
            end,
          })
          local futHandler = setmetatable({}, {
            __call = function()
              return thenable
            end,
          })
          local adopted = Future.resolve(chost, 7):next(futHandler):await()
          expect(rawequal(adopted, thenable)).to.equal(true)
          expect(futureCalls).to.equal(1)
        end)
        assert(okDrive, driveErr)
      end)
      F.enter(host)
      assert(okCtx, errCtx)
      expect(seenCtx).to.equal("subscriber")
      expect(seenCatchCtx).to.equal("subscriber")
    end
  end)
end)
