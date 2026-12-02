local cordis = require("cordis")
local U = require("kit.util")
local FiberState = cordis.FiberState

describe("provider check invalidation", function()
  it("retains an unchecked replacement installed during a failing check", function()
    local root = U.root()
    local withdraw
    withdraw = root:provide("svc", 1, function()
      withdraw()
      root:provide("svc", 2)
      return false
    end)
    local seen
    local fiber = cordis.await(root:inject({ "svc" }, function(ctx)
      seen = ctx.svc
    end))
    expect(root.svc).to.equal(2)
    expect(fiber.state).to.equal(FiberState.ACTIVE)
    expect(seen).to.equal(2)
  end)

  it("retains the replacement installed by a throwing error logger", function()
    local root = U.root()
    local withdraw = root:provide("svc", 1, function()
      error("check failed")
    end)
    root.logger.error = function()
      withdraw()
      root:provide("svc", 2)
      error("logger failed")
    end
    local seen
    local fiber = cordis.await(root:inject({ "svc" }, function(ctx)
      seen = ctx.svc
    end))
    expect(root.svc).to.equal(2)
    expect(fiber.state).to.equal(FiberState.ACTIVE)
    expect(seen).to.equal(2)
  end)

  it("keeps the consumer pending after its provider withdraws during a check", function()
    local root = U.root()
    local withdraw
    withdraw = root:provide("svc", 1, function()
      withdraw()
      return false
    end)
    local fiber = cordis.await(root:inject({ "svc" }, function() end))
    expect(root.svc).to.equal(nil)
    expect(fiber.state).to.equal(FiberState.PENDING)
    expect(fiber._store.svc).to.equal(nil)
  end)

  it("discards the old store and its check sequence when replacing the component", function()
    local root = U.root()
    local old = { inject = { "svc" }, apply = function() end }
    local new = { apply = function() end }
    local withdraw = root:provide("svc", 1, function()
      root.registry:replace(old, new)
      return true
    end)
    local fiber = cordis.await(root:use(old))
    expect(root.registry:get(new)).to.equal(fiber.runtime)
    expect(fiber.state).to.equal(FiberState.ACTIVE)
    expect(fiber._store.svc).to.equal(nil)
    expect((fiber._checkSeq or {}).svc).to.equal(nil)
    cordis.await(fiber:restart())
    withdraw()
    root:close():await()
  end)

  it("rechecks the sequence after a reentrant unchecked lookup", function()
    local root = U.root()
    local withdraw = root:provide("svc", "old")
    local original = root.reflect.getImpl
    local replaced = false
    root.reflect.getImpl = function(self, name, ...)
      local impl = original(self, name, ...)
      if name == "svc" and not replaced then
        replaced = true
        withdraw()
        root:provide("svc", "new")
      end
      return impl
    end
    local fiber = cordis.await(root:inject({ "svc" }, function() end))
    expect(replaced).to.equal(true)
    expect(fiber.state).to.equal(FiberState.ACTIVE)
    expect(fiber.ctx.svc).to.equal("new")
    root:close():await()
  end)
end)
