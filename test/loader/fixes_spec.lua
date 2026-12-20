-- Library-own tests: loader defects found in review, each against
-- the upstream behaviour it restores.
local cordis = require("cordis")
local L = require("cordis.loader")
local T = require("loader.mock_loader")

local FiberState = cordis.FiberState
local proto = cordis.proto

local function expr(source)
  return { __luaExpr = source }
end

describe("loader fixes", function()
  -- an inject value that evaluates to nil keeps the dependency
  -- (upstream entry.ts:151-157 keeps the key; registry.ts:43 reads an empty
  -- config as a dependency without config)
  it("keeps a dependency whose inject value evaluates to nil", function()
    local root, loader = T.setup()
    local plug = loader:mock("plug", function() end)

    loader:create({ id = "a", name = "plug", inject = { db = expr("nil") } }):await()
    loader:await():await()
    local entry = loader.store.a
    expect(T.keys(entry.inject)).to.deep.equal({ "db" })
    expect(entry.outerFiber.state).to.equal(FiberState.PENDING)
    expect(plug).to.have.length(0)

    root:provide("db", {})
    loader:await():await()
    expect(plug).to.have.length(1)
  end)

  -- a name that is neither in the context nor a global raises, as an
  -- unbound identifier does in JS (utils.ts:7), which disables the entry
  -- (entry.ts:105-113)
  it("disables an entry whose disabled expression reads an unknown name", function()
    local _, loader = T.setup()
    local plug = loader:mock("plug", function() end)

    loader:create({ id = "a", name = "plug", disabled = expr("missingFlag") }):await()
    loader:await():await()
    expect(loader.store.a.disabled).to.equal(true)
    expect(plug).to.have.length(0)
    expect(function()
      L.evaluate(cordis.proto.create(nil), "missingFlag")
    end).to.throw("missingFlag is not defined")
    -- globals are still reachable
    expect(L.evaluate(cordis.proto.create(nil), "math.max(1, 2)")).to.equal(2)
  end)

  -- options given as JS-like objects are merged and copied by their own
  -- keys (entry.ts:76-85, tree.ts:160-163)
  it("applies options and patches given as JS-like objects", function()
    local _, loader = T.setup()
    local plug = loader:mock("plug", function() end)

    local id = loader:create(proto.create(nil, { id = "a", name = "plug", config = { n = 1 } })):await()
    loader:await():await()
    expect(loader:expectFiber(id).state).to.equal(FiberState.ACTIVE)

    loader:update(id, proto.create(nil, { config = { n = 2 } })):await()
    loader:await():await()
    expect(T.args(plug, #plug.calls)[2]).to.deep.equal({ n = 2 })

    loader:update(id, proto.create(nil, { disabled = true })):await()
    loader:await():await()
    expect(loader.store[id].disabled).to.equal(true)
    expect(loader.store[id].innerFiber.uid).to.equal(nil)
  end)

  -- a sequence with a hole is not an array, so a group with such
  -- a config is rejected before the tree changes (utils.ts:163-208)
  it("rejects a group config with a hole", function()
    local _, loader = T.setup()
    loader:mock("plug", function() end)

    -- a generated list with a hole at 2, for which `#` still reports 5
    local config = {}
    for i = 1, 5 do
      config[i] = { id = "x" .. i, name = "plug" }
    end
    config[2] = nil
    expect(#config).to.equal(5)
    expect(L.validateOptions({ name = "group", group = true, config = config }, ":")).to.deep.equal({
      { message = "config must be an array", path = { "config" } },
    })
    expect(loader:create({ name = "@cordisjs/group", group = true, config = config })).to.reject(
      "config must be an array"
    )
    expect(loader.root.data).to.deep.equal({})
    expect(loader.store.x5).to.equal(nil)
  end)

  -- expressions inside a table with a metatable are evaluated through its
  -- own fields (utils.ts:33-43); the metatable is kept
  it("evaluates expressions inside a config table with a metatable", function()
    local _, loader = T.setup()
    loader:mock("settings", function(ctx)
      ctx:provide("settings", { token = "t1" })
    end)
    local plug = loader:mock("plug", function() end)

    local config = setmetatable({ token = expr("settings.token") }, { __index = { region = "eu" } })
    loader
      :read({
        { id = "settings", name = "settings" },
        { id = "a", name = "plug", inject = { "settings" }, config = config },
      })
      :await()
    expect(plug).to.have.length(1)
    local received = T.args(plug, 1)[2]
    expect(rawget(received, "token")).to.equal("t1")
    expect(received.region).to.equal("eu")
  end)
end)

describe("loader interpolation of opaque values", function()
  -- a value whose metatable is protected (`__metatable`): getmetatable returns that field, not the
  -- metatable, so it cannot be copied; it is kept as an opaque value
  it("keeps a config value with a protected metatable as it is", function()
    for _, protection in ipairs({ false, "locked" }) do
      local value = setmetatable({ token = expr("1 + 1") }, { __metatable = protection })
      local out = L.interpolate(cordis.proto.create(nil), { client = value, n = expr("2") })
      expect(rawequal(out.client, value)).to.equal(true)
      expect(out.n).to.equal(2)
    end
  end)
end)

describe("loader release fixes", function()
  it("rejects duplicate IDs on create and ID changes on update before mutating rows or committing", function()
    local _, loader = T.setup()
    loader:mock("plug", function() end)
    loader:create({ id = "x", name = "plug" }):await()
    local commits = {}
    loader.commit = function(_, change)
      commits[#commits + 1] = change
    end

    expect(loader:create({ id = "x", name = "plug" })).to.reject("already exists")
    expect(loader.root.data).to.have.length(1)
    expect(commits).to.have.length(0)

    expect(loader:update("x", { id = "y" })).to.reject("cannot change entry id")
    expect(loader.store.x.options.id).to.equal("x")
    expect(commits).to.have.length(0)

    expect(loader:update("x", { id = cordis.null })).to.reject("cannot change entry id")
    expect(loader.store.x.options.id).to.equal("x")
    expect(commits).to.have.length(0)
  end)

  it("rejects moving a group into itself or its descendant", function()
    local _, loader = T.setup()
    local a = loader:create({ id = "a", name = "@cordisjs/group", group = true, config = {} }):await()
    local b = loader:create({ id = "b", name = "@cordisjs/group", group = true, config = {} }, a):await()
    local commits = {}
    loader.commit = function(_, change)
      commits[#commits + 1] = change
    end

    expect(loader:update(a, {}, a)).to.reject("cannot move group")
    expect(loader:update(a, {}, b)).to.reject("cannot move group")
    expect(loader.store.a.parent).to.equal(loader.root)
    expect(loader.store.b.parent).to.equal(loader.store.a.subgroup)
    expect(commits).to.have.length(0)
  end)

  it(
    "supports reentrant interpolation on shared metatable tables, deterministic key order, and proto.defineOwn swap",
    function()
      local order = {}
      local shared = setmetatable({ a = expr("1 + 1") }, { __index = { fallback = true } })
      local res = L.interpolate({
        bump = function(k)
          order[#order + 1] = k
          if k == "nested" then
            -- reentrant interpolate call on the same metatable table
            local inner = L.interpolate(cordis.proto.create(nil), shared)
            expect(inner.a).to.equal(2)
          end
          return k
        end,
      }, {
        z = expr('bump("z")'),
        a = expr('bump("a")'),
        m = expr('bump("m")'),
        nested = expr('bump("nested")'),
        shared1 = shared,
        shared2 = shared,
      })
      expect(order).to.deep.equal({ "a", "m", "nested", "z" })
      expect(res.shared1.a).to.equal(2)
      expect(res.shared2.a).to.equal(2)
      expect(res.shared1.fallback).to.equal(true)

      local setterCalled = false
      local base = proto.proxy(proto.create(nil), {
        set = function()
          setterCalled = true
          return true
        end,
      })
      local target = proto.create(base)
      local src = proto.create(nil, { x = 42 })
      L.swap(target, src)
      expect(setterCalled).to.equal(false)
      expect(proto.getOwn(target, "x")).to.equal(42)
    end
  )

  -- #20: guard malformed config rows on group disposal & cross-tree move/enumeration
  it("disposes valid entries and enumerates cross-tree members cleanly despite rejected malformed rows", function()
    local root, loader = T.setup()
    root.logger.error = function() end
    local stopped = 0
    loader:mock("plug", function()
      return function()
        stopped = stopped + 1
      end
    end)

    -- 1. Group disposal (stop) with non-table and invalid-id rejected rows
    loader.root
      :update({
        true,
        123,
        { id = {}, name = "plug" },
        { name = 42 },
        { id = "good1", name = "plug" },
      })
      :await()
    loader:await():await()
    expect(loader.store.good1 ~= nil).to.equal(true)
    cordis.await(root:close())
    expect(stopped).to.equal(1)

    -- 2. Cross-tree move of a group containing rejected malformed rows
    local root2, loader2 = T.setup()
    root2.logger.error = function() end
    loader2:mock("plug", function() end)
    local SubTree = cordis.class("FixesSubTree", L.EntryTree)
    SubTree.inject = { "loader" }
    function SubTree:commit() end
    function SubTree:import(name)
      if name == "@cordisjs/group" then
        return cordis.Future.resolve(self.ctx.host, L.Group)
      end
      return loader2:import(name)
    end
    SubTree[cordis.symbols.init] = function(self)
      return self.root:update({ { id = "g", name = "@cordisjs/group", group = true, config = {} } })
    end
    loader2.modules["subtree"] = SubTree

    loader2.root
      :update({
        { id = "sub", name = "subtree" },
        { id = "grp", name = "@cordisjs/group", group = true, config = {} },
      })
      :await()
    loader2:await():await()
    local subtree = loader2.store.sub.subtree
    loader2.store.grp.subgroup
      :update({
        false,
        "bad-row",
        { id = {}, name = "plug" },
        { id = "child", name = "plug" },
      })
      :await()
    loader2:await():await()

    loader2:update("grp", { config = { { id = "child", name = "plug" } } }, "sub:g"):await()
    loader2:await():await()
    expect(subtree.store.grp ~= nil).to.equal(true)
    expect(subtree.store.child ~= nil).to.equal(true)
    expect(loader2.store.grp).to.equal(nil)
    expect(loader2.store.child).to.equal(nil)
    cordis.await(root2:close())
  end)

  -- #21: validate target index before unlinking on move
  it("preserves original entry placement when move position is invalid", function()
    local _, loader = T.setup()
    loader:mock("plug", function() end)
    local a = loader:create({ id = "a", name = "plug" }):await()
    local b = loader:create({ id = "b", name = "plug" }):await()
    local dst = loader:create({ id = "dst", name = "@cordisjs/group", group = true, config = {} }):await()

    for _, badPos in ipairs({ 1.5, 0 / 0, "2", {} }) do
      expect(loader:update(a, {}, dst, badPos)).to.reject("position must be an integer")
      expect(loader.store[a].parent).to.equal(loader.root)
      expect(loader.root.data[1].id).to.equal(a)
      expect(loader.root.data[2].id).to.equal(b)
      expect(loader.store[dst].subgroup.data).to.deep.equal({})
    end

    local rawOpts = { name = "plug" }
    expect(loader:create(rawOpts, dst, 1.5)).to.reject("position must be an integer")
    expect(rawOpts.id).to.equal(nil)
    expect(loader.store[dst].subgroup.data).to.deep.equal({})
  end)

  -- #24: prevent obsolete replaced groups from accepting new entries
  it("rejects entries targeting obsolete replaced groups while allowing temporarily rebuilding groups", function()
    local root, loader = T.setup()
    loader:mock("plug", function() end)
    loader:mock("plain", function() end)

    -- 1. Replacing a group with an ordinary component via loader:update
    local g1 = loader:create({ id = "g1", name = "@cordisjs/group", group = true, config = {} }):await()
    local oldGroup1 = loader.store[g1].subgroup
    loader:update(g1, { name = "plain", group = cordis.null }):await()
    loader:await():await()

    expect(loader:create({ id = "orphan1", name = "plug" }, g1)).to.reject("not a group")
    expect(loader.store.orphan1).to.equal(nil)
    expect(#oldGroup1.data).to.equal(0)

    local existing = loader:create({ id = "existing", name = "plug" }):await()
    expect(loader:update(existing, {}, g1)).to.reject("not a group")
    expect(loader.store[existing].parent).to.equal(loader.root)

    expect(oldGroup1:create({ id = "orphan2", name = "plug" })).to.reject("disposed group")
    expect(loader.store.orphan2).to.equal(nil)
    expect(oldGroup1:update({ { id = "orphan3", name = "plug" } })).to.reject("disposed group")

    -- 2. Replacing Group with a plain component directly via registry:replace
    local g2 = loader:create({ id = "g2", name = "@cordisjs/group", group = true, config = {} }):await()
    local oldGroup2 = loader.store[g2].subgroup
    local PlainComp = function() end
    root.registry:replace(L.Group, PlainComp)
    loader:await():await()
    expect(loader:create({ id = "orphan4", name = "plug" }, g2)).to.reject("not a group")
    expect(loader.store.orphan4).to.equal(nil)
    expect(oldGroup2:create({ id = "orphan5", name = "plug" })).to.reject("disposed group")
    root.registry:replace(PlainComp, L.Group)

    -- 3. Group replaced by a new Group instance: oldGroup reference is obsolete
    local g3 = loader:create({ id = "g3", name = "@cordisjs/group", group = true, config = {} }):await()
    local oldGroup3 = loader.store[g3].subgroup
    loader:update(g3, { inject = { "missingSvc" } }):await()
    -- Temporarily rebuilding group still rejects create (inactive fiber) without stranding store/data
    expect(loader:create({ id = "orphan6", name = "plug" }, g3)).to.reject("disposed group")
    expect(loader.store.orphan6).to.equal(nil)
    expect(oldGroup3:create({ id = "orphan7", name = "plug" })).to.reject("disposed group")
    -- Transferring an existing entry into a temporarily rebuilding group still succeeds
    loader:update(existing, {}, g3):await()
    expect(loader.store[existing].parent).to.equal(oldGroup3)
    -- Complete rebuild by providing missingSvc -> new Group takes over; oldGroup3 stays obsolete
    root:provide("missingSvc", {})
    loader:await():await()
    expect(loader.store[g3].subgroup ~= oldGroup3).to.equal(true)
    expect(oldGroup3:create({ id = "orphan8", name = "plug" })).to.reject("disposed group")
    expect(loader.store.orphan8).to.equal(nil)

    -- 4. Rebuilding @cordisjs/group created without `group = true` still accepts entry transfers
    local root4, loader4 = T.setup()
    loader4:mock("plug", function() end)
    loader4:mock("settings", function(ctx)
      ctx:provide("settings", { ok = true })
    end)
    loader4
      :read({
        { id = "settings", name = "settings" },
        { id = "ga", name = "@cordisjs/group", config = { { id = "gx", name = "plug" } } },
        { id = "gb", name = "@cordisjs/group", config = {} },
      })
      :await()
    loader4:update("gb", { inject = { "settings", "missingGroupDep" } }):await()
    loader4:update("gx", {}, "gb"):await()
    expect(loader4.store.gx.parent).to.equal(loader4.store.gb.subgroup)
    -- Renaming such a group to a plain component still rejects subsequent entry moves
    loader4:update("gb", { name = "plain" }):await()
    loader4:await():await()
    expect(loader4:update("gx", {}, "gb")).to.reject("not a group")
    cordis.await(root4:close())
  end)
end)

describe("loader P1 lifecycle fixes: #8, #12", function()
  -- #8: keep removed loader entries tracked until asynchronous disposal completes
  it("waits in tree:await() for async disposal of removed entries", function()
    local _, loader = T.setup()
    local gate, open = cordis.Future.withResolvers(loader.ctx.host)
    local disposed = false
    loader:mock("slow", function()
      return function()
        gate:await()
        disposed = true
      end
    end)

    local id = loader:create({ id = "s", name = "slow" }):await()
    loader:await():await()
    expect(loader:expectFiber(id).state).to.equal(FiberState.ACTIVE)

    loader:remove(id)
    expect(loader.store[id]).to.equal(nil)

    local settled = false
    local waiting = loader:await():next(function()
      settled = true
    end)
    T.sleep()
    expect(disposed).to.equal(false)
    expect(settled).to.equal(false)

    open()
    waiting:await()
    expect(disposed).to.equal(true)
    expect(settled).to.equal(true)
  end)

  it(
    "waits in tree:await() when a group update removes an entry with async disposal or an already-disabled entry",
    function()
      local _, loader = T.setup()
      local gate1, open1 = cordis.Future.withResolvers(loader.ctx.host)
      local gate2, open2 = cordis.Future.withResolvers(loader.ctx.host)
      local done1, done2 = false, false
      loader:mock("s1", function()
        return function()
          gate1:await()
          done1 = true
        end
      end)
      loader:mock("s2", function()
        return function()
          gate2:await()
          done2 = true
        end
      end)
      loader:mock("settings", function(ctx)
        ctx:provide("settings", {})
      end)

      loader
        :read({
          { id = "settings", name = "settings" },
          { id = "a", name = "s1" },
          { id = "b", name = "s2", inject = { "settings" } },
        })
        :await()

      -- Disable b (clears outerFiber while innerFiber disposes), then remove both via root:update
      loader:update("b", { disabled = true }):await()
      loader.root:update({ { id = "settings", name = "settings" } }):await()

      local settled = false
      local waiting = loader:await():next(function()
        settled = true
      end)
      T.sleep()
      expect(settled).to.equal(false)
      expect(done1).to.equal(false)
      expect(done2).to.equal(false)

      open1()
      T.sleep()
      expect(done1).to.equal(true)
      expect(settled).to.equal(false)

      open2()
      waiting:await()
      expect(done2).to.equal(true)
      expect(settled).to.equal(true)
    end
  )

  -- #12: keep previous loader generations tracked and sequenced across nonblocking disable -> re-enable
  it("preserves nonblocking disable and sequences re-enable after async disposal completes", function()
    local _, loader = T.setup()
    local gate, open = cordis.Future.withResolvers(loader.ctx.host)
    local applies, disposes = 0, 0
    local plug = loader:mock("plug", function()
      applies = applies + 1
      local gen = applies
      return function()
        if gen == 1 then
          gate:await()
        end
        disposes = disposes + 1
      end
    end)

    local id = loader:create({ id = "p", name = "plug" }):await()
    loader:await():await()
    expect(applies).to.equal(1)

    -- Disable must remain nonblocking (resolves before gate opens)
    loader:update(id, { disabled = true }):await()
    T.sleep()
    expect(applies).to.equal(1)
    expect(disposes).to.equal(0)

    -- Re-enable before async disposal completes
    local reenable = loader:update(id, { disabled = cordis.null })
    T.sleep()
    expect(applies).to.equal(1)
    expect(disposes).to.equal(0)

    local settled = false
    local waiting = loader:await():next(function()
      settled = true
    end)
    T.sleep()
    expect(settled).to.equal(false)
    expect(applies).to.equal(1)

    open()
    reenable:await()
    waiting:await()
    expect(disposes).to.equal(1)
    expect(applies).to.equal(2)
    expect(loader:expectFiber(id).state).to.equal(FiberState.ACTIVE)
    expect(loader.ctx.registry:get(plug).fibers:length()).to.equal(1)
  end)

  it("sequences re-enable after async disposal for entries with inject (outerFiber)", function()
    local _, loader = T.setup()
    local gate, open = cordis.Future.withResolvers(loader.ctx.host)
    local applies, disposes = 0, 0
    loader:mock("settings", function(ctx)
      ctx:provide("settings", {})
    end)
    local plug = loader:mock("plug", function()
      applies = applies + 1
      local gen = applies
      return function()
        if gen == 1 then
          gate:await()
        end
        disposes = disposes + 1
      end
    end)

    loader
      :read({
        { id = "settings", name = "settings" },
        { id = "p", name = "plug", inject = { "settings" } },
      })
      :await()
    expect(applies).to.equal(1)

    loader:update("p", { disabled = true }):await()
    local reenable = loader:update("p", { disabled = cordis.null })
    T.sleep()
    expect(applies).to.equal(1)
    expect(disposes).to.equal(0)

    local settled = false
    local waiting = loader:await():next(function()
      settled = true
    end)
    T.sleep()
    expect(settled).to.equal(false)

    open()
    reenable:await()
    waiting:await()
    expect(disposes).to.equal(1)
    expect(applies).to.equal(2)
    expect(loader:expectFiber("p").state).to.equal(FiberState.ACTIVE)
    expect(loader.ctx.registry:get(plug).fibers:length()).to.equal(1)
  end)

  it("does not apply when disabled again or removed while awaiting previous generation disposal", function()
    local _, loader = T.setup()
    local gate1, open1 = cordis.Future.withResolvers(loader.ctx.host)
    local gate2, open2 = cordis.Future.withResolvers(loader.ctx.host)
    local applies, disposes = 0, 0
    loader:mock("p1", function()
      applies = applies + 1
      return function()
        gate1:await()
        disposes = disposes + 1
      end
    end)
    loader:mock("p2", function()
      applies = applies + 1
      return function()
        gate2:await()
        disposes = disposes + 1
      end
    end)

    loader:read({ { id = "a", name = "p1" }, { id = "b", name = "p2" } }):await()
    expect(applies).to.equal(2)

    -- a: disable -> re-enable -> disable again before gate1 opens
    loader:update("a", { disabled = true }):await()
    loader:update("a", { disabled = cordis.null })
    loader:update("a", { disabled = true }):await()

    -- b: disable -> re-enable -> remove before gate2 opens
    loader:update("b", { disabled = true }):await()
    loader:update("b", { disabled = cordis.null })
    loader:remove("b")

    T.sleep()
    expect(applies).to.equal(2)
    expect(disposes).to.equal(0)

    open1()
    open2()
    loader:await():await()
    expect(disposes).to.equal(2)
    expect(applies).to.equal(2)
    expect(loader.store.a.disabled).to.equal(true)
    expect(loader.store.b).to.equal(nil)
  end)

  it("waits for async disposal after _reject removes an existing entry and on nested subtrees", function()
    local L2 = require("cordis.loader")
    local _, loader = T.setup()
    local gate1, open1 = cordis.Future.withResolvers(loader.ctx.host)
    local gate2, open2 = cordis.Future.withResolvers(loader.ctx.host)
    local done1, done2 = false, false

    loader:mock("slow1", function()
      return function()
        gate1:await()
        done1 = true
      end
    end)
    loader:mock("slow2", function()
      return function()
        gate2:await()
        done2 = true
      end
    end)

    local Tree = cordis.class("SubTree", L2.EntryTree)
    Tree.inject = { "loader" }
    function Tree:commit() end
    function Tree:import()
      return cordis.Future.resolve(self.ctx.host, loader.modules.slow2)
    end
    Tree[cordis.symbols.init] = function(self)
      return self.root:update({ { id = "sub", name = "slow2" } })
    end
    loader.modules.tree = Tree

    loader
      :read({
        { id = "a", name = "slow1" },
        { id = "t", name = "tree" },
      })
      :await()

    local subtree = loader.store.t.subtree
    -- Trigger EntryGroup:_reject on existing entry "a" via invalid options
    loader.root:update({ { id = "a", name = 123 }, { id = "t", name = "tree" } }):await()
    subtree:remove("sub")

    local settled = false
    local waiting = loader:await():next(function()
      settled = true
    end)
    T.sleep()
    expect(settled).to.equal(false)
    expect(done1).to.equal(false)
    expect(done2).to.equal(false)

    open1()
    open2()
    waiting:await()
    expect(done1).to.equal(true)
    expect(done2).to.equal(true)
    expect(settled).to.equal(true)
  end)

  it("sequences re-enable after self-dispose with async cleanup", function()
    local _, loader = T.setup()
    local gate, open = cordis.Future.withResolvers(loader.ctx.host)
    local applies, disposes = 0, 0
    loader:mock("selfdisposing", function(ctx)
      applies = applies + 1
      local gen = applies
      if gen == 1 then
        ctx.fiber:dispose()
      end
      return function()
        if gen == 1 then
          gate:await()
        end
        disposes = disposes + 1
      end
    end)

    local id = loader:create({ id = "s", name = "selfdisposing" }):await()
    T.sleep()
    expect(applies).to.equal(1)
    expect(disposes).to.equal(0)

    local reenable = loader:update(id, { disabled = cordis.null })
    T.sleep()
    expect(applies).to.equal(1)

    open()
    reenable:await()
    loader:await():await()
    expect(disposes).to.equal(1)
    expect(applies).to.equal(2)
    expect(loader:expectFiber(id).state).to.equal(FiberState.ACTIVE)
  end)

  it("sequences re-enable after self-dispose inside async apply with async disposer", function()
    local _, loader = T.setup()
    local gate1, open1 = cordis.Future.withResolvers(loader.ctx.host)
    local gate2, open2 = cordis.Future.withResolvers(loader.ctx.host)
    local applies, disposes = 0, 0
    local plug = loader:mock("asyncself", function(ctx)
      applies = applies + 1
      local gen = applies
      if gen == 1 then
        ctx.fiber:dispose()
        return cordis.async(function()
          gate1:await()
          return function()
            gate2:await()
            disposes = disposes + 1
          end
        end)()
      end
    end)

    local id = loader:create({ id = "s", name = "asyncself" }):await()
    T.sleep()
    expect(applies).to.equal(1)
    expect(disposes).to.equal(0)

    local reenable = loader:update(id, { disabled = cordis.null })
    T.sleep()
    expect(applies).to.equal(1)

    open1()
    T.sleep()
    -- Generation 1 is now UNLOADING on gate2; generation 2 must not start yet.
    expect(applies).to.equal(1)
    expect(disposes).to.equal(0)

    local settled = false
    local waiting = loader:await():next(function()
      settled = true
    end)
    T.sleep()
    expect(settled).to.equal(false)
    expect(applies).to.equal(1)

    open2()
    reenable:await()
    waiting:await()
    expect(disposes).to.equal(1)
    expect(applies).to.equal(2)
    expect(loader:expectFiber(id).state).to.equal(FiberState.ACTIVE)
    expect(loader.ctx.registry:get(plug).fibers:length()).to.equal(1)
  end)

  it("waits in tree:await() for pending subtree tasks when the subtree entry is removed or rejected", function()
    local L2 = require("cordis.loader")
    local _, loader = T.setup()
    local gate1, open1 = cordis.Future.withResolvers(loader.ctx.host)
    local gate2, open2 = cordis.Future.withResolvers(loader.ctx.host)
    local importDone1, importDone2 = false, false

    local Tree = cordis.class("PendingSubTree", L2.EntryTree)
    Tree.inject = { "loader" }
    function Tree:commit() end
    function Tree:import(name)
      if name == "slow1" then
        return cordis.async(function()
          gate1:await()
          importDone1 = true
          return function() end
        end)()
      elseif name == "slow2" then
        return cordis.async(function()
          gate2:await()
          importDone2 = true
          return function() end
        end)()
      end
      return cordis.Future.resolve(self.ctx.host, function() end)
    end
    loader.modules.tree = Tree

    loader
      :read({
        { id = "t1", name = "tree" },
        { id = "t2", name = "tree" },
      })
      :await()

    local sub1 = loader.store.t1.subtree
    local sub2 = loader.store.t2.subtree
    sub1.root:update({ { id = "child1", name = "slow1" } })
    sub2.root:update({ { id = "child2", name = "slow2" } })
    T.sleep()

    -- Remove t1 directly, and reject t2 via invalid options in root:update
    loader:remove("t1")
    loader.root:update({ { id = "t2", name = 123 } }):await()

    local settled = false
    local waiting = loader:await():next(function()
      settled = true
    end)
    T.sleep()
    expect(settled).to.equal(false)
    expect(importDone1).to.equal(false)
    expect(importDone2).to.equal(false)

    open1()
    T.sleep()
    expect(importDone1).to.equal(true)
    expect(settled).to.equal(false)

    open2()
    waiting:await()
    expect(importDone2).to.equal(true)
    expect(settled).to.equal(true)
  end)

  it("wakes an await=true loader consumer once a removed entry's async disposal settles", function()
    local _, loader = T.setup()
    local gate1, open1 = cordis.Future.withResolvers(loader.ctx.host)
    local gate2, open2 = cordis.Future.withResolvers(loader.ctx.host)
    local gate3, open3 = cordis.Future.withResolvers(loader.ctx.host)
    loader:mock("slow1", function()
      return function()
        gate1:await()
      end
    end)
    loader:mock("slow2", function()
      return function()
        gate2:await()
      end
    end)
    loader:mock("selfasync", function(ctx)
      ctx.fiber:dispose()
      return function()
        gate3:await()
      end
    end)
    local consumerApplies = 0
    loader:mock("consumer", function()
      consumerApplies = consumerApplies + 1
    end)

    loader:create({ id = "s1", name = "slow1" }):await()
    loader:await():await()

    -- Remove s1 while consumer waits on loader { await = true }
    loader:remove("s1")
    loader:create({ id = "c1", name = "consumer", inject = { loader = { await = true } } }):await()
    T.sleep()
    expect(consumerApplies).to.equal(0)
    expect(loader.store.c1.outerFiber.state).to.equal(FiberState.PENDING)

    open1()
    T.sleep()
    expect(consumerApplies).to.equal(1)
    expect(loader:expectFiber("c1").state).to.equal(FiberState.ACTIVE)

    -- Also verify disabled entry and self-disposing entry without outerFiber wake a waiting consumer
    loader:create({ id = "s2", name = "slow2" }):await()
    loader:await():await()
    loader:update("s2", { disabled = true }):await()
    loader:create({ id = "c2", name = "consumer", inject = { loader = { await = true } } }):await()
    T.sleep()
    expect(consumerApplies).to.equal(1)
    open2()
    T.sleep()
    expect(consumerApplies).to.equal(2)
    expect(loader:expectFiber("c2").state).to.equal(FiberState.ACTIVE)

    loader:create({ id = "s3", name = "selfasync" }):await()
    T.sleep()
    loader:create({ id = "c3", name = "consumer", inject = { loader = { await = true } } }):await()
    T.sleep()
    expect(consumerApplies).to.equal(2)
    open3()
    T.sleep()
    expect(consumerApplies).to.equal(3)
    expect(loader:expectFiber("c3").state).to.equal(FiberState.ACTIVE)
  end)

  it("drains multi-phase self-dispose inertia inside a removed subtree before tree:await() resolves", function()
    local L2 = require("cordis.loader")
    local _, loader = T.setup()
    local gateA, openA = cordis.Future.withResolvers(loader.ctx.host)
    local gateB, openB = cordis.Future.withResolvers(loader.ctx.host)
    local cleaned = false

    local Tree = cordis.class("MultiPhaseSubTree", L2.EntryTree)
    Tree.inject = { "loader" }
    function Tree:commit() end
    function Tree:import(name)
      if name == "child" then
        return cordis.Future.resolve(self.ctx.host, function(ctx)
          ctx.fiber:dispose()
          return cordis.async(function()
            gateA:await()
            return function()
              gateB:await()
              cleaned = true
            end
          end)()
        end)
      end
      return cordis.Future.resolve(self.ctx.host, function() end)
    end
    loader.modules.tree = Tree

    loader:read({ { id = "t", name = "tree" } }):await()
    local subtree = loader.store.t.subtree
    subtree:create({ id = "sub", name = "child" }):await()
    T.sleep()

    loader:remove("t")
    local settled = false
    local waiting = loader:await():next(function()
      settled = true
    end)
    T.sleep()
    expect(settled).to.equal(false)
    expect(cleaned).to.equal(false)

    -- Future A resolves (child transitions from LOADING/_reload to UNLOADING/_unload on Future B)
    openA()
    T.sleep()
    expect(cleaned).to.equal(false)
    expect(settled).to.equal(false)

    openB()
    waiting:await()
    expect(cleaned).to.equal(true)
    expect(settled).to.equal(true)
  end)

  it("normalizes cordis.null optional entry IDs to generated string IDs", function()
    local _, loader = T.setup()
    local plug = loader:mock("plug", function() end)

    local id1 = loader:create({ id = cordis.null, name = "plug" }):await()
    local id2 = loader:create({ id = cordis.null, name = "plug" }):await()
    loader:await():await()

    expect(type(id1)).to.equal("string")
    expect(type(id2)).to.equal("string")
    expect(id1 ~= id2).to.equal(true)
    expect(loader.store[cordis.null]).to.equal(nil)
    expect(loader.store[id1].options.id).to.equal(id1)
    expect(loader.store[id2].options.id).to.equal(id2)
    expect(plug).to.have.length(2)

    -- EntryGroup:update also treats cordis.null IDs as anonymous rather than colliding
    loader:read({ { id = cordis.null, name = "plug" }, { id = cordis.null, name = "plug" } }):await()
    loader:await():await()
    expect(loader.store[cordis.null]).to.equal(nil)
    expect(type(loader.data[1].id)).to.equal("string")
    expect(type(loader.data[2].id)).to.equal("string")
    expect(loader.data[1].id ~= loader.data[2].id).to.equal(true)
  end)

  it(
    "skips redundant proto.setPrototypeOf calls in Entry:_patchContext when parent prototypes are unchanged",
    function()
      local root, loader = T.setup()
      loader:mock("plug", function() end)
      local resolveEpoch = require("cordis.resolve_epoch")

      local id = loader:create({ id = "same-parent", name = "plug", config = { n = 1 } }):await()
      loader:await():await()
      local entry = loader.store[id]

      local calls = 0
      local origSetProto = proto.setPrototypeOf
      proto.setPrototypeOf = function(o, p)
        if rawequal(o, entry.ctx) or rawequal(o, entry._intercept) then
          calls = calls + 1
        end
        return origSetProto(o, p)
      end
      local ok, err = pcall(function()
        local peBefore = proto._protoEpoch.n
        local cvBefore = proto._ctxVersion.n
        local reBefore = resolveEpoch.n
        -- Calling setPrototypeOf with the same prototype is also a no-op
        proto.setPrototypeOf(entry.ctx, proto.getPrototypeOf(entry.ctx))
        expect(proto._protoEpoch.n).to.equal(peBefore)
        expect(proto._ctxVersion.n).to.equal(cvBefore)
        expect(resolveEpoch.n).to.equal(reBefore)

        calls = 0
        loader:update(id, { config = { n = 2 } }):await()
        loader:await():await()
        expect(calls).to.equal(0)

        -- Moving into a group does re-parent self.ctx and self._intercept
        local gid = loader:create({ id = "grp", name = "@cordisjs/group", group = true, config = {} }):await()
        loader:update(id, {}, gid):await()
        loader:await():await()
        expect(calls).to.equal(2)
        expect(rawequal(proto.getPrototypeOf(entry.ctx), loader.store[gid].subgroup.ctx)).to.equal(true)
      end)
      proto.setPrototypeOf = origSetProto
      if not ok then
        error(err, 0)
      end
      expect(root.registry.size >= 0).to.equal(true)
    end
  )

  it("evaluates Lua expressions against Config schema when updating a FAILED loader entry", function()
    local root, loader = T.setup()
    root.logger.error = require("kit.spy").fn()
    local fail = true
    local seen = {}
    local Config = {
      ["~standard"] = {
        version = 1,
        vendor = "test",
        validate = function(value)
          if value and type(value.value) == "number" and value.value > 0 then
            return { value = value }
          end
          return { issues = { { message = "value must be a positive number" } } }
        end,
      },
    }

    loader:mock("provider", function(ctx)
      ctx:provide("foo", { value = 42, bad = -1 })
    end)
    local consumer = loader:mock("consumer", function(_, cfg)
      seen[#seen + 1] = cfg.value
      if fail then
        error(cordis.Error.new("boom"))
      end
    end)
    consumer.Config = Config

    loader
      :read({
        { id = "1", name = "consumer", inject = { "foo" }, config = { value = expr("foo.value") } },
        { id = "2", name = "provider" },
      })
      :await()
    loader:await():await()
    expect(loader:expectFiber("1").state).to.equal(FiberState.FAILED)

    -- Invalid evaluated expression is rejected before modifying fiber.config
    expect(loader:update("1", { config = { value = expr("foo.bad") } })).to.reject("value must be a positive number")
    expect(loader:expectFiber("1").state).to.equal(FiberState.FAILED)
    expect(loader:expectFiber("1").config).to.deep.equal({ value = expr("foo.value") })

    -- Valid evaluated expression passes schema validation and recovers
    fail = false
    loader:update("1", { config = { value = expr("foo.value") } }):await()
    loader:await():await()
    expect(loader:expectFiber("1").state).to.equal(FiberState.ACTIVE)
    expect(seen).to.deep.equal({ 42, 42 })
  end)

  it("joins in-flight fiber disposal on entry move during owner restart", function()
    local L2 = require("cordis.loader")
    local root, loader = T.setup()
    root:provide("dep", {})
    local gate, open = cordis.Future.withResolvers(root.host)
    local entered, done, starts = false, false, 0

    local FileTree = cordis.class("MoveRebuildTree", L2.EntryTree)
    function FileTree:commit() end
    function FileTree:import(name)
      return loader:import(name)
    end
    loader.modules.filetree = FileTree
    loader.modules.old = function(ctx)
      starts = starts + 1
      if starts == 1 then
        ctx.fiber.parent:effect(function()
          return function()
            entered = true
            return gate:next(function()
              done = true
            end)
          end
        end)
      end
    end
    loader.modules.new = function()
      starts = starts + 1
    end

    loader:create({ id = "f", name = "filetree" }):await()
    loader:await():await()
    local f = loader:resolve("f")
    local sub = f.subtree
    sub:create({ id = "x", name = "old", inject = { "dep" } }):await()
    sub:await():await()

    local restart = f.innerFiber:restart()
    T.sleep(1)
    expect(entered).to.equal(true)
    expect(done).to.equal(false)

    local opTask = loader:update("f:x", { name = "new" }, cordis.null)
    local subWait = sub:await()
    local allWait = loader:await()
    T.sleep(1)
    expect(opTask:state()).to.equal("pending")
    expect(starts).to.equal(1)

    open()
    restart:await()
    opTask:await()
    subWait:await()
    allWait:await()
    expect(done).to.equal(true)
    expect(starts).to.equal(2)
  end)

  it("keeps loader:await() pending for removed subtree entry until in-flight outer disposal settles", function()
    local L2 = require("cordis.loader")
    local root, loader = T.setup()
    root:provide("dep", {})
    local gate, open = cordis.Future.withResolvers(root.host)
    local entered, done = false, false

    local SubTree = cordis.class("RemovedSubTree", L2.EntryTree)
    function SubTree:commit() end
    function SubTree:import(name)
      return loader:import(name)
    end
    loader.modules.subtree = SubTree
    loader.modules.leaf = function() end

    loader:create({ id = "x", name = "subtree", inject = { "dep" } }):await()
    loader:await():await()
    local x = loader:resolve("x")
    x.subtree:create({ id = "y", name = "leaf" }):await()
    x.subtree:await():await()
    x.outerFiber.ctx:effect(function()
      return function()
        entered = true
        return gate:next(function()
          done = true
        end)
      end
    end)

    local shutdown = loader.root.ctx.fiber:dispose()
    T.sleep(1)
    expect(entered).to.equal(true)
    expect(done).to.equal(false)

    loader:remove("x")
    local waiting = loader:await()
    T.sleep(1)
    expect(waiting:state()).to.equal("pending")

    open()
    shutdown:await()
    waiting:await()
    expect(done).to.equal(true)
  end)

  it("preserves public one-shot fiber:dispose() nil on repeat while entry/loader still join cleanup", function()
    local root, loader = T.setup()
    root:provide("dep", {})
    local gate, open = cordis.Future.withResolvers(loader.ctx.host)
    local entered, done = false, false

    loader.modules.slow = function()
      return function()
        entered = true
        return gate:next(function()
          done = true
        end)
      end
    end

    loader:create({ id = "g", name = "@cordisjs/group", group = true, config = {} }):await()
    loader:create({ id = "x", name = "slow", inject = { "dep" } }, "g"):await()
    loader:await():await()
    local x = loader:resolve("x")
    local xf = x.outerFiber

    loader:remove("g")
    T.sleep(1)
    expect(entered).to.equal(true)
    expect(done).to.equal(false)

    -- Group holder already consumed the public one-shot dispose(); repeat public dispose() returns nil,
    -- whereas entry:dispose() and loader:await() internally join the in-flight cleanup.
    expect(xf:dispose()).to.equal(nil)
    local entryWait = x:dispose()
    local loaderWait = loader:await()
    T.sleep(1)
    expect(entryWait:state()).to.equal("pending")
    expect(loaderWait:state()).to.equal("pending")

    open()
    entryWait:await()
    loaderWait:await()
    expect(done).to.equal(true)
  end)

  -- a group providing a service disposes its descendant dependents before its
  -- own effects; they must see the group UNLOADING (entry case 2), not ACTIVE,
  -- or each child entry is committed as disabled
  it("does not disable the child entries of a providing group that disposes itself", function()
    local _, loader = T.setup()
    local ProvidingGroup = cordis.class("ProvidingGroup", L.Group)
    function ProvidingGroup:constructor(ctx, config)
      L.Group.constructor(self, ctx, config)
      ctx:provide("grpSvc", { ok = true })
    end
    local Child = cordis.class("Child")
    Child.inject = { "grpSvc" }
    function Child:constructor() end
    loader:mock("pgroup", ProvidingGroup)
    loader:mock("child", Child)
    loader:create({ id = "grp1", name = "pgroup", group = true, config = { { id = "ch1", name = "child" } } }):await()
    T.sleep()
    expect(loader:expectFiber("ch1").state).to.equal(FiberState.ACTIVE)

    loader.changes = {}
    cordis.await(loader:expectFiber("grp1"):dispose())
    T.sleep()
    expect(#loader.changes).to.equal(1)
    expect(loader.changes[1].id).to.equal("grp1")
    expect(loader.changes[1].options.disabled).to.equal(true)
    expect(loader.store.grp1.options.config[1].disabled).to.equal(nil)
  end)
end)
