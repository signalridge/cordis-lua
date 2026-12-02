local cordis = require("cordis")
local U = require("kit.util")
local spy = require("kit.spy")
local Future = cordis.Future

local function expectRejected(task, reason)
  expect(task:state()).to.equal("rejected")
  local ok, err = pcall(task.await, task)
  expect(ok).to.equal(false)
  expect(rawequal(err, reason)).to.equal(true)
end

local function effectWithCleanup(root, callback, label)
  local cleanup = spy.fn(callback)
  local off = root:effect(function()
    return cleanup
  end, label)
  return off, cleanup
end

describe("effect cleanup", function()
  it("returns nil when a synchronous disposer calls itself", function()
    local off, cleanup
    off, cleanup = effectWithCleanup(U.root(), function()
      return off()
    end)
    expect(off()).to.equal(nil)
    expect(#cleanup.calls).to.equal(1)
  end)

  it("can await a repeat call inside an async disposer", function()
    local hold, open = Future.withResolvers(U.host())
    local calls = 0
    local off
    off = U.root():effect(function()
      return cordis.async(function()
        cordis.await(off())
        calls = calls + 1
        hold:await()
      end)
    end)
    local first = off()
    U.sleep(0)
    expect(first:state()).to.equal("pending")
    expect(calls).to.equal(1)
    open()
    first:await()
    expect(calls).to.equal(1)
  end)

  local function combinedCleanup(kind, root, repeatOff, hold, trigger)
    if kind == "all" then
      return function()
        return Future.all(root.host, { Future.resolve(root.host, repeatOff()), hold })
      end
    elseif kind == "serial" then
      root:on("cleanup", repeatOff)
      root:on("cleanup", function()
        return hold
      end)
      return function()
        return root:serial("cleanup")
      end
    end
    -- Build the next/finally chain before disposal starts.
    local chain = trigger[kind](trigger, repeatOff)
    return function()
      return chain:next(function()
        return hold
      end)
    end
  end

  for _, kind in ipairs({ "all", "next", "finally", "serial" }) do
    for _, outcome in ipairs({ "fulfills", "rejects" }) do
      it(kind .. " " .. outcome .. " after the independent gate settles", function()
        local root = U.root()
        local hold, open, reject = Future.withResolvers(root.host)
        local trigger, start = Future.withResolvers(root.host)
        local off, cleanup
        local repeatOff = spy.fn(function()
          return off()
        end)
        off, cleanup = effectWithCleanup(root, combinedCleanup(kind, root, repeatOff, hold, trigger))
        local first = off()
        start()
        U.sleep(0)
        expect(first:state()).to.equal("pending")
        if outcome == "rejects" then
          local reason = {}
          reject(reason)
          U.sleep(0)
          expectRejected(first, reason)
        else
          open()
          U.sleep(0)
          expect(first:state()).to.equal("fulfilled")
        end
        expect(#cleanup.calls).to.equal(1)
        expect(#repeatOff.calls).to.equal(1)
      end)
    end
  end

  for _, order in ipairs({ "inner first", "outer first" }) do
    it("joins the inner cleanup when it calls the outer disposer, " .. order, function()
      local root = U.root()
      local gate, enter = Future.withResolvers(root.host)
      local hold, _, reject = Future.withResolvers(root.host)
      local outer
      local inner, cleanup = effectWithCleanup(root, function()
        return gate:next(function()
          expect(outer()).to.equal(nil)
          return hold
        end)
      end)
      outer = root:effect(function()
        return inner
      end)
      local first
      if order == "inner first" then
        first = inner()
      end
      local owner = outer()
      expect(inner()).to.equal(nil)
      enter()
      U.sleep(0)
      expect(owner:state()).to.equal("pending")
      local reason = {}
      reject(reason)
      U.sleep(0)
      expectRejected(owner, reason)
      if order == "inner first" then
        expectRejected(first, reason)
      end
      expect(#cleanup.calls).to.equal(1)
    end)
  end

  for _, setup in ipairs({ "explicit await", "async return" }) do
    it("collects the same cleanup through " .. setup, function()
      local root = U.root()
      local hold, _, reject = Future.withResolvers(root.host)
      local inner, cleanup = effectWithCleanup(root, function()
        return hold
      end, "inner")
      local outer
      if setup == "explicit await" then
        local alias = inner:await()
        outer = root:effect(function()
          return alias
        end, "outer")
      else
        outer = root:effect(
          cordis.async(function()
            return inner
          end),
          "outer"
        )
      end
      outer:await()
      local effects = root.fiber:getEffects()
      expect(#effects).to.equal(1)
      expect(effects[1].label).to.equal("outer")
      expect(#effects[1].children).to.equal(1)
      expect(effects[1].children[1].label).to.equal("inner")
      expect(#outer[cordis.Context.effect].children).to.equal(1)
      expect(outer[cordis.Context.effect].children[1].label).to.equal("inner")
      local first = inner()
      local owner = outer()
      U.sleep(0)
      expect(owner:state()).to.equal("pending")
      local reason = {}
      reject(reason)
      U.sleep(0)
      expectRejected(first, reason)
      expectRejected(owner, reason)
      expect(#cleanup.calls).to.equal(1)
    end)
  end

  it("treats a forwarding closure as a public call", function()
    local root = U.root()
    local hold, _, reject = Future.withResolvers(root.host)
    local inner, cleanup = effectWithCleanup(root, function()
      return hold
    end)
    local outer = root:effect(function()
      return function()
        return inner()
      end
    end)
    local first = inner()
    cordis.await(outer())
    expect(first:state()).to.equal("pending")
    local reason = {}
    reject(reason)
    U.sleep(0)
    expectRejected(first, reason)
    expect(#cleanup.calls).to.equal(1)
  end)

  it("skips a collected cleanup that has already rejected", function()
    local root = U.root()
    local hold, _, reject = Future.withResolvers(root.host)
    local turn, resume = Future.withResolvers(root.host)
    local inner, cleanup = effectWithCleanup(root, function()
      return hold
    end)
    local outer = root:effect(cordis.iter(function(yield)
      yield(inner)
      yield(function()
        return turn
      end)
    end))
    local first, owner = inner(), outer()
    local reason = {}
    reject(reason)
    U.sleep(0)
    expectRejected(first, reason)
    expect(owner:state()).to.equal("pending")
    resume()
    owner:await()
    expect(#cleanup.calls).to.equal(1)
  end)

  it("retains the owner registration when an iterator yields its own disposer", function()
    local root = U.root()
    local gate, open = Future.withResolvers(root.host)
    local calls = 0
    local off
    off = root:effect(cordis.asyncIter(function(yield)
      gate:await()
      yield(function()
        calls = calls + 1
      end)
      yield(off)
    end))
    open()
    off:await()
    expect(#root.fiber:getEffects()).to.equal(1)
    root:close():await()
    expect(calls).to.equal(1)
  end)

  it("keeps the first request and owner pending while setup rolls back", function()
    local root = U.root()
    local setup, _, failSetup = Future.withResolvers(root.host)
    local ready, entered = root.host.latch(), root.host.latch()
    local hold, _, reject = Future.withResolvers(root.host)
    local calls = 0
    local off = root:effect(cordis.asyncIter(function(yield)
      yield(function()
        calls = calls + 1
        entered:open()
        hold:await()
      end)
      ready:open()
      setup:await()
    end))
    ready:wait()
    local first = off()
    local close = root:close()
    local setupErr = {}
    failSetup(setupErr)
    entered:wait()
    U.sleep(0)
    expect(first:state()).to.equal("pending")
    expect(close:state()).to.equal("pending")
    local reason = {}
    reject(reason)
    U.sleep(0)
    expectRejected(first, setupErr)
    expect(#root.logger.buffer >= 1).to.equal(true)
    expect(rawequal(root.logger.buffer[1].args[1], reason)).to.equal(true)
    close:await()
    expect(calls).to.equal(1)
  end)

  it("logs rollback failure and keeps setup error when both fail", function()
    local root = U.root()
    local setup, _, failSetup = Future.withResolvers(root.host)
    local ready, entered = root.host.latch(), root.host.latch()
    local hold, _, reject = Future.withResolvers(root.host)
    local calls = 0
    local off = root:effect(cordis.asyncIter(function(yield)
      yield(function()
        calls = calls + 1
        entered:open()
        hold:await()
      end)
      ready:open()
      setup:await()
    end))
    ready:wait()
    local first = off()
    local setupErr = {}
    failSetup(setupErr)
    entered:wait()
    U.sleep(0)
    expect(first:state()).to.equal("pending")
    local reason = {}
    reject(reason)
    U.sleep(0)
    expectRejected(first, setupErr)
    expect(#root.logger.buffer).to.equal(1)
    expect(rawequal(root.logger.buffer[1].args[1], reason)).to.equal(true)
    expect(calls).to.equal(1)
  end)

  for _, phase in ipairs({ "during setup", "during rollback", "after rollback" }) do
    it("propagates setup failure through first off() requested " .. phase, function()
      local root = U.root()
      local setup, _, failSetup = Future.withResolvers(root.host)
      local ready, entered = root.host.latch(), root.host.latch()
      local hold, resolveHold = Future.withResolvers(root.host)
      local calls = 0
      local off = root:effect(cordis.asyncIter(function(yield)
        yield(function()
          calls = calls + 1
          entered:open()
          hold:await()
        end)
        ready:open()
        setup:await()
      end))
      ready:wait()
      local setupErr = {}
      local first
      if phase == "during setup" then
        first = off()
        expect(off()).to.equal(nil)
        failSetup(setupErr)
        entered:wait()
        U.sleep(0)
        expect(first:state()).to.equal("pending")
        resolveHold()
      elseif phase == "during rollback" then
        failSetup(setupErr)
        entered:wait()
        first = off()
        expect(off()).to.equal(nil)
        U.sleep(0)
        expect(first:state()).to.equal("pending")
        resolveHold()
      else
        failSetup(setupErr)
        entered:wait()
        resolveHold()
        U.sleep(0)
        first = off()
        expect(off()).to.equal(nil)
      end
      U.sleep(0)
      expectRejected(first, setupErr)
      expect(off()).to.equal(nil)
      expect(calls).to.equal(1)
    end)
  end

  it("keeps framework-owned joins free of setup errors when setup fails", function()
    local root = U.root()
    local setup, _, failSetup = Future.withResolvers(root.host)
    local ready, entered = root.host.latch(), root.host.latch()
    local hold, resolveHold = Future.withResolvers(root.host)
    local inner = root:effect(cordis.asyncIter(function(yield)
      yield(function()
        entered:open()
        hold:await()
      end)
      ready:open()
      setup:await()
    end))
    ready:wait()
    local outer = root:effect(function()
      return inner
    end)
    local setupErr = {}
    failSetup(setupErr)
    entered:wait()
    local owner = outer()
    U.sleep(0)
    expect(owner:state()).to.equal("pending")
    resolveHold()
    U.sleep(0)
    expect(owner:state()).to.equal("fulfilled")
    expect(#root.logger.buffer).to.equal(0)
    local late = inner()
    U.sleep(0)
    expectRejected(late, setupErr)
    expect(inner()).to.equal(nil)
  end)

  it("propagates setup failure to first off() after root:close() joined during setup", function()
    local root = U.root()
    local ready, openReady = Future.withResolvers(root.host)
    local entered, openEntered = Future.withResolvers(root.host)
    local setup, _, failSetup = Future.withResolvers(root.host)
    local hold, resolveHold = Future.withResolvers(root.host)
    local inner = root:effect(cordis.asyncIter(function(yield)
      yield(function()
        openEntered()
        return hold
      end)
      openReady()
      setup:await()
    end))
    ready:await()
    local closing = root:close()
    U.sleep(0)
    expect(closing:state()).to.equal("pending")
    local first = inner()
    expect(inner()).to.equal(nil)
    expect(first:state()).to.equal("pending")
    local setupErr = {}
    failSetup(setupErr)
    entered:await()
    expect(closing:state()).to.equal("pending")
    expect(first:state()).to.equal("pending")
    resolveHold()
    closing:await()
    U.sleep(0)
    expect(closing:state()).to.equal("fulfilled")
    expectRejected(first, setupErr)
    expect(inner()).to.equal(nil)
  end)

  it("propagates setup failure to first off() after outer effect joined during setup", function()
    local root = U.root()
    local ready, openReady = Future.withResolvers(root.host)
    local entered, openEntered = Future.withResolvers(root.host)
    local setup, _, failSetup = Future.withResolvers(root.host)
    local hold, resolveHold = Future.withResolvers(root.host)
    local inner = root:effect(cordis.asyncIter(function(yield)
      yield(function()
        openEntered()
        return hold
      end)
      openReady()
      setup:await()
    end))
    ready:await()
    local outer = root:effect(function()
      return inner
    end)
    local owner = outer()
    U.sleep(0)
    expect(owner:state()).to.equal("pending")
    local first = inner()
    expect(inner()).to.equal(nil)
    expect(first:state()).to.equal("pending")
    local setupErr = {}
    failSetup(setupErr)
    entered:await()
    expect(owner:state()).to.equal("pending")
    expect(first:state()).to.equal("pending")
    resolveHold()
    U.sleep(0)
    expect(owner:state()).to.equal("fulfilled")
    expectRejected(first, setupErr)
    expect(inner()).to.equal(nil)
  end)

  it("resolves first off() normally if setup succeeds after owner joined during setup", function()
    local root = U.root()
    local ready, openReady = Future.withResolvers(root.host)
    local setup, resolveSetup = Future.withResolvers(root.host)
    local hold, resolveHold = Future.withResolvers(root.host)
    local inner = root:effect(cordis.asyncIter(function(yield)
      yield(function()
        return hold
      end)
      openReady()
      setup:await()
    end))
    ready:await()
    local outer = root:effect(function()
      return inner
    end)
    local owner = outer()
    U.sleep(0)
    local first = inner()
    expect(inner()).to.equal(nil)
    resolveSetup()
    U.sleep(0)
    expect(owner:state()).to.equal("pending")
    expect(first:state()).to.equal("pending")
    resolveHold()
    U.sleep(0)
    expect(owner:state()).to.equal("fulfilled")
    expect(first:state()).to.equal("fulfilled")
    expect(first:await()).to.equal(nil)
    expect(inner()).to.equal(nil)
  end)

  for _, case in ipairs({
    { name = "nil", err = nil },
    { name = "false", err = false },
  }) do
    it("preserves " .. case.name .. " setup failure identity during setup and post-rollback off()", function()
      local function checkReason(f)
        U.sleep(0)
        expect(f:state()).to.equal("rejected")
        local seen = {}
        local ran = false
        f:catch(function(e)
          ran = true
          seen = e
        end)
        U.sleep(0)
        expect(ran).to.equal(true)
        expect(seen).to.equal(case.err)
      end

      -- during setup (direct Future preserves nil without lua error() stringification)
      do
        local root = U.root()
        local setup, _, failSetup = Future.withResolvers(root.host)
        local off = root:effect(function()
          return setup
        end)
        local first = off()
        expect(off()).to.equal(nil)
        failSetup(case.err)
        checkReason(first)
      end

      -- after rollback
      do
        local root = U.root()
        local setup, _, failSetup = Future.withResolvers(root.host)
        local off = root:effect(function()
          return setup
        end)
        failSetup(case.err)
        U.sleep(0)
        local late = off()
        expect(off()).to.equal(nil)
        checkReason(late)
      end
    end)
  end

  it("preserves false setup failure identity when off() is called during active rollback", function()
    local root = U.root()
    local ready, openReady = Future.withResolvers(root.host)
    local entered, openEntered = Future.withResolvers(root.host)
    local setup, _, failSetup = Future.withResolvers(root.host)
    local hold, resolveHold = Future.withResolvers(root.host)
    local inner = root:effect(cordis.asyncIter(function(yield)
      yield(function()
        openEntered()
        return hold
      end)
      openReady()
      setup:await()
    end))
    ready:await()
    failSetup(false)
    entered:await()
    local first = inner()
    expect(inner()).to.equal(nil)
    expect(first:state()).to.equal("pending")
    resolveHold()
    U.sleep(0)
    expect(first:state()).to.equal("rejected")
    local seen = {}
    local ran = false
    first:catch(function(e)
      ran = true
      seen = e
    end)
    U.sleep(0)
    expect(ran).to.equal(true)
    expect(seen).to.equal(false)
  end)
end)
