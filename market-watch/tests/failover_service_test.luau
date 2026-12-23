--!nonstrict
local btc, eth = "huobi:spot:btcusdt", "huobi:spot:ethusdt"
local history_key = "market.history:" .. btc
local now, state, jobs, command, settings, env
local responses = {
  rate = { status = "error", ["err-code"] = "rate-limit" },
  missing = { code = -1121 },
  unknown = { status = "error", ["err-code"] = "invalid-symbol" },
  primary = { status = "ok", data = { { open = 10, close = 12, low = 9, high = 13, vol = 20 } } },
  backup = { { 1, 10, 13, 9, 11, 20 } },
  search = { coins = { { id = "bitcoin", symbol = "BTC", name = "Bitcoin" } } },
  price = { bitcoin = { usd = 14 } },
  throttled = { status = { error_code = 429 } },
}
local function start(options, list)
  now, state, jobs, settings = 1700001000000, {}, {}, options or {}
  settings.refresh_interval = 1
  responses.runtime = {
    watch_list = list or { btc }, bar_coin = btc, carousel_enabled = true, carousel_ids = { btc },
    price_alerts = { [btc] = { enabled = true, upper_price = 100 } },
  }
  local host = {
    getConfig = function(key) return settings[key] end,
    nowMs = function() return now end,
    setUpdateInterval = function() end,
    commandExists = function() return true end,
    pluginDataDir = function() return "/mock" end,
    mkdirAll = function() return true end,
    readFile = function(path) if path == "/mock/market.json" then return "runtime" end end,
    writeFile = function(path) assert(path ~= "/mock/market.json", "unexpected runtime write"); return true end,
    fileExists = function() return true end,
    fileInfo = function() return { size = 1 } end,
    log = function(message)
      assert(not message:find("interrupted"), message)
    end,
    tr = function(key) return key end,
    json = { encode = function() return "{}" end, decode = function(body) return responses[body] end },
    state = {
      get = function(key) return state[key] end,
      set = function(key, value) state[key] = value end,
      watch = function(key, callback) if key == "market.cmd" then command = callback end end,
    },
    runAsync = function(argv, callback)
      table.insert(jobs, { url = argv[#argv], callback = callback })
      return true
    end,
  }
  env = setmetatable({ noctalia = host }, { __index = _G })
  env.require = function(path) return assert(loadfile(path, "t", env))() end
  assert(loadfile("service.luau", "t", env))()
end
local function tick(ms)
  now = now + (ms or 0)
  env.update()
end
local function find(fragment)
  for i, job in ipairs(jobs) do
    if job.url:find(fragment, 1, true) then return i end
  end
end
local function reply(fragment, body)
  local i = assert(find(fragment), "missing request " .. fragment)
  table.remove(jobs, i).callback({ exitCode = body and 0 or 1, stdout = body or "" })
end
local function expect(source, reason)
  local c = state["market.config"]
  assert(c.source == source and c.primary_source == "huobi", c.source)
  assert(c.using_fallback == (source ~= "huobi"))
  if reason then assert(c.fallback_reason == reason, c.fallback_reason) end
  assert(c.watch_list[1] == btc and c.bar_coin == btc and c.carousel.ids[1] == btc)
  assert(c.price_alerts[btc].upper_price == 100)
  return c.history_epoch
end
local primary, backup = "api.huobi.pro", "api.binance.com"
start({ backup_data_source = "okx" }, { btc, eth, "huobi:spot:solusdt" })
reply(primary)
reply(primary, "bad-json")
expect("huobi")
reply(primary, "rate")
expect("okx", "provider-error")

start(nil, { btc, eth })
reply(primary, "unknown")
reply(primary, "primary")
tick()
expect("huobi")
assert(not state["market.watch"][1].available)

start(nil, { btc, eth })
reply(primary)
reply(primary)
reply(backup, "missing")
reply(backup, "backup")
tick()
expect("binance")
assert(not state["market.watch"][1].available and state["market.watch"][2].available)
assert(state["market.instruments"][btc].status ~= "unresolved")
assert(state["market.quotes"][eth].close == 11)

start()
local epoch = expect("huobi")
command({ op = "history_request", id = btc })
assert(state[history_key])
reply("size=1")
assert(expect("binance", "network-error") > epoch and not state[history_key])
reply(backup, "backup")
tick()
assert(state["market.quotes"][btc].close == 11)
command({ op = "history_request", id = btc })
assert(find("limit=300") and state[history_key].source == "binance")
epoch = state[history_key].epoch
reply("limit=300", "backup")
tick(119999)
assert(not find("size=1"))
reply(backup, "backup")
tick(1)
reply("size=1", "rate")
expect("binance")
tick(120000)
reply("size=1", "primary")
tick()
assert(expect("huobi", "") > epoch and not state[history_key])
assert(state["market.quotes"][btc].close == 12)

local function cascade()
  start()
  reply(primary, "bad-json")
  expect("binance", "parse-error")
  reply(backup, "missing")
  expect("okx")
  reply("okx.com")
  expect("coingecko")
  tick()
end
cascade()
reply("/search?", "search")
reply("simple/price", "price")
tick(9999)
assert(not find("simple/price") and state["market.quotes"][btc].close == 14)
tick(1)
assert(find("simple/price") and not find("/search?"))
cascade()
reply("/search?", "throttled")
expect("huobi")
assert(not find(primary))
tick(1000)
reply(primary)
expect("huobi")
command({ op = "force_refresh" })
reply(primary)
expect("binance")
command({ op = "force_refresh" })
expect("huobi")
assert(find(primary))

start({ auto_failover = false })
reply(primary)
expect("huobi")
for _, key in ipairs({ "auto_failover", "proxy_url" }) do
  start()
  reply(primary)
  settings[key] = "socks5://localhost:1080"
  if key == "auto_failover" then settings[key] = false end
  env.onConfigChanged()
  expect("huobi")
  assert(find(primary))
end
start()
tick(61000)
expect("binance")
reply(primary, "primary")
expect("binance")
start()
reply(primary, "primary")
tick()
reply(primary)
expect("huobi")
tick(3000)
reply(primary)
expect("binance")
assert(state["market.quotes"][btc].close == 12)
start({ data_source = "coingecko", market_type = "perpetual" }, { "btc" })
tick()
reply("/search?", "throttled")
assert(state["market.config"].source == "huobi" and state["market.config"].market_type == "perpetual")
reply("hbdm.com", "primary")
tick()
assert(state["market.quotes"].btc.close == 12)
tick(120000)
reply("/search?", "search")
reply("simple/price", "price")
tick()
assert(state["market.config"].source == "coingecko" and state["market.config"].market_type == "spot")
assert(state["market.quotes"].btc.close == 14)

start()
local host = env.noctalia
local read_file, write_file = host.readFile, host.writeFile
host.expandPath = function(path) return path end
responses.imported = { watch_list = { "eth" }, bar_coin = "eth" }
host.readFile = function(path)
  if path == "~/Downloads/market-watch-config.json" then return "imported" end
  return read_file(path)
end
host.writeFile = function() return true end
command({ op = "import_config" })
host.writeFile = write_file
assert(state["market.config"].watch_list[1] == "eth")
reply("symbol=ethusdt")
assert(state["market.config"].source == "binance", "bare imported watch must count toward failover")

start({ auto_failover = false })
reply(primary)
tick()
assert(not find(primary) and state["market.status"][btc].next_retry_at > now)
settings.proxy_url = "socks5://localhost:1080"
env.onConfigChanged()
assert(find(primary), "proxy change must retry immediately during primary backoff")

print("Failover, cooldown, recovery, canonical identity and history tests passed")
