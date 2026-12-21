# 复查后端回归（2026-12-18）：P1-6 / P1-8 / P1-12 / P2-3
# 运行: Rscript tests/test_review_api.R （项目根目录）

if (.Platform$OS.type == "windows") {
  ok <- tryCatch(nzchar(Sys.setlocale("LC_CTYPE", ".UTF-8")), error = function(e) FALSE)
  if (!ok) try(Sys.setlocale("LC_CTYPE", "Chinese (Simplified)_China.utf8"), silent = TRUE)
}
options(warn = 1)
for (f in sort(list.files(file.path(getwd(), "R"), pattern = "\\.R$", full.names = TRUE))) {
  source(f, encoding = "UTF-8")
}
suppressPackageStartupMessages(library(ggplot2))

pass <- 0; fail <- 0
ok <- function(label, cond) {
  if (isTRUE(cond)) { cat("[OK]", label, "\n"); pass <<- pass + 1 }
  else { cat("[FAIL]", label, "\n"); fail <<- fail + 1 }
}

ws <- file.path(tempdir(), paste0("gg-review-", as.integer(stats::runif(1, 1, 1e9))))
dir.create(ws, showWarnings = FALSE, recursive = TRUE)
DataStore$bind(file.path(ws, "userdata"))
Pins$bind(file.path(ws, "pins.json"))
EditStore$bind(file.path(ws, "edits.json"))
# 与 run.R 一致：production STATE 是 environment；list 会因值语义看不到 handler 写入
STATE <- list2env(list(
  version = "1.0.0",
  meta = list(),
  data_store = DataStore,
  pin_store = Pins,
  edit_store = EditStore,
  raw_data = NULL,
  raw_data_err = NULL,
  plot_dir = file.path(ws, "plots"),
  dist_dir = file.path(getwd(), "dist"),
  allowed_hosts = c("127.0.0.1", "localhost", "::1")
), parent = emptyenv())
dir.create(STATE$plot_dir, showWarnings = FALSE, recursive = TRUE)
app <- ggspec_api_app(STATE)

call_api <- function(path, body = list(), method = "POST") {
  tmp <- tempfile()
  writeLines(jsonlite::toJSON(body, auto_unbox = TRUE, null = "null"), tmp, useBytes = TRUE)
  con <- file(tmp, open = "rb")
  on.exit({ try(close(con), silent = TRUE); unlink(tmp) }, add = TRUE)
  req <- list(PATH_INFO = path, REQUEST_METHOD = method, QUERY_STRING = "",
              HTTP_HOST = "127.0.0.1:4321", CONTENT_TYPE = "application/json",
              .bodyData = con)
  res <- app$call(req)
  txt <- if (is.raw(res$body)) rawToChar(res$body) else paste(as.character(res$body), collapse = "")
  list(status = as.integer(res$status), txt = txt,
       json = tryCatch(jsonlite::fromJSON(txt, simplifyVector = FALSE),
                       error = function(e) NULL))
}

## ---- P1-6 /api/data/delete：id 校验，路径穿越不进 unlink ------------------
cat("\n-- P1-6 /api/data/delete 路径穿越 --\n")
victim <- file.path(ws, "victim.rds")
saveRDS(list(secret = TRUE), victim)
uid <- DataStore$add(data.frame(x = 1:3, y = 4:6), "删除测试")
r <- call_api("/api/data/delete", list(id = "../victim"))
ok("拒绝 ../victim（400）", identical(r$status, 400L))
ok("穿越目标文件未被删除", file.exists(victim))
r <- call_api("/api/data/delete", list(id = paste0(uid, "/../../victim")))
ok("拒绝 u1/../../victim（400）", identical(r$status, 400L))
ok("复合穿越目标文件未被删除", file.exists(victim))
r <- call_api("/api/data/delete", list(id = sub("^u", "", uid)))
ok("拒绝不带 u 前缀的 id（400）", identical(r$status, 400L))
ok("合法条目的数据文件仍在", file.exists(file.path(ws, "userdata", paste0(uid, ".rds"))))
r <- call_api("/api/data/delete", list(id = "u999999"))
ok("不存在的用户数据 id 返回 404", identical(r$status, 404L) && identical(r$json$ok, FALSE))
r <- call_api("/api/data/delete", list(id = uid))
ok("存在的用户数据删除成功（200）", identical(r$status, 200L) && isTRUE(r$json$ok))
ok("合法条目删除后 info 为 NULL 且文件已删",
   is.null(DataStore$info(uid)) &&
     !file.exists(file.path(ws, "userdata", paste0(uid, ".rds"))))

## ---- P2-3 图库：id 永不复用；remove 清理缩略图/快照；thumb 校验条目 ----------
cat("\n-- P2-3 图库 id 与文件清理 --\n")
p1 <- Pins$add('{"layers":[]}', "图1")
p2 <- Pins$add('{"layers":[]}', "图2")
ok("初始 id 为 P1/P2", identical(c(p1, p2), c("P1", "P2")))
writeLines("fake-thumb", Pins$thumb_path(p2))
saveRDS(data.frame(a = 1), Pins$data_path(p2))
ok("P2 缩略图/快照文件已写入",
   file.exists(Pins$thumb_path(p2)) && file.exists(Pins$data_path(p2)))
r <- call_api("/api/pins/delete", list(id = p2))
ok("删除 P2 返回 200", identical(r$status, 200L) && isTRUE(r$json$ok))
ok("删除 P2 同时清理缩略图与快照",
   !file.exists(Pins$thumb_path(p2)) && !file.exists(Pins$data_path(p2)))
r <- call_api("/api/pins/thumb/P2.png", method = "GET")
ok("已删除 P2 的缩略图路由返回 404", identical(r$status, 404L))
p3 <- Pins$add('{"layers":[]}', "图3")
ok("P1,P2 删除 P2 后新建得到 P3（不复用 P2）", identical(p3, "P3"))
c4 <- Pins$add_code("代码图", "plot(1:3)", character(0), list(mode = "none"), list())
ok("后续代码图条目得到 P4", identical(c4, "P4"))
r <- call_api("/api/pins/delete", list(id = c4))
ok("删除最高编号 P4", identical(r$status, 200L))
Pins$bind(file.path(ws, "pins.json"))
p5 <- Pins$add('{"layers":[]}', "图5")
ok("重新 bind 后新建得到 P5（高水位持久化）", identical(p5, "P5"))
# 旧版本遗留的孤儿文件也占号
writeLines("legacy-thumb", Pins$thumb_path("P9"))
Pins$bind(file.path(ws, "pins.json"))
p10 <- Pins$add('{"layers":[]}', "图10")
ok("遗留孤儿文件占用的编号不被复用", identical(p10, "P10"))
# 条目不存在但孤儿文件存在：仍必须 404
orphan_id <- "P77"
writeLines("orphan-thumb", Pins$thumb_path(orphan_id))
r <- call_api("/api/pins/thumb/P77.png", method = "GET")
ok("不存在条目即使有孤儿缩略图也返回 404", identical(r$status, 404L))
# 存在条目的缩略图仍可访问
writeLines("real-thumb", Pins$thumb_path(p1))
r <- call_api("/api/pins/thumb/P1.png", method = "GET")
ok("存在条目的缩略图仍可访问", identical(r$status, 200L))
# 删除端点收到非法 id 不得删目录外文件
r <- call_api("/api/pins/delete", list(id = "../../victim"))
ok("pins/delete 非法 id 不删除外部文件", file.exists(victim))

## ---- P1-8 代码图数据快照：rawrender pinId / pins/open -------------------------
cat("\n-- P1-8 代码图数据快照 --\n")
snap_df <- data.frame(x = 1:5, y = c(10, 20, 15, 25, 30))
uid2 <- DataStore$add(snap_df, "快照数据")
code <- "ggplot(df, aes(x, y)) + geom_point()"
r <- call_api("/api/pins/save-code", list(
  code = code, label = "快照代码图", packages = list("ggplot2"),
  source = list(type = "user", id = uid2), prep = list(),
  renderOpts = list(width = 240, height = 160, dpi = 72)
))
ok("保存代码图成功", identical(r$status, 200L) && isTRUE(r$json$ok))
code_pin <- r$json$id
ok("代码图条目保存了数据快照文件",
   is.character(code_pin) && file.exists(Pins$data_path(code_pin)))
saved <- readRDS(Pins$data_path(code_pin))
ok("快照内容为准备后的数据",
   is.data.frame(saved) && nrow(saved) == 5L && all(c("x", "y") %in% names(saved)))

# P2-8：rawrender 的数据只交给本次渲染（显式 data_df），不写共享的 state$raw_data。
# 用一个哨兵值验证各种分支都不会动它（多标签页不再互相覆盖）。
sentinel <- data.frame(sentinel = 1L)
# 1) spec 无数据源：仍应使用快照，而不是被 resolve(NULL) 覆盖
STATE$raw_data <- sentinel
r <- call_api("/api/rawrender", list(
  code = code, spec = list(data = list(source = list(type = "none"))),
  pinId = code_pin, width = 240, height = 160, dpi = 72
))
ok("rawrender pinId：spec=none 仍按快照成功渲染",
   identical(r$status, 200L) && isTRUE(r$json$ok) && nzchar(r$json$pngUrl %||% ""))
ok("rawrender pinId：不写共享 state$raw_data（保留哨兵）",
   identical(STATE$raw_data, sentinel))

# 2) spec 指向另一个数据集：不得用当前数据集覆盖快照
STATE$raw_data <- sentinel
r <- call_api("/api/rawrender", list(
  code = code, spec = list(data = list(source = list(type = "dataset", name = "mpg"))),
  pinId = code_pin, width = 240, height = 160, dpi = 72
))
ok("rawrender pinId：当前 spec 指向 mpg 也不覆盖快照",
   identical(r$status, 200L) && isTRUE(r$json$ok) && identical(STATE$raw_data, sentinel))

# 3) 不带 pinId：仍按 spec 解析数据，但不写入共享 raw_data
STATE$raw_data <- sentinel
r <- call_api("/api/rawrender", list(
  code = "ggplot(df, aes(class, hwy)) + geom_point()",
  spec = list(data = list(source = list(type = "dataset", name = "mpg"))),
  width = 240, height = 160, dpi = 72
))
ok("rawrender 无 pinId：仍按 spec 解析数据",
   identical(r$status, 200L) && isTRUE(r$json$ok))
ok("rawrender 无 pinId：不写共享 state$raw_data（保留哨兵）",
   identical(STATE$raw_data, sentinel))

# 4) 非法 pinId 被拒绝且不改写 raw_data
before_raw <- STATE$raw_data
r <- call_api("/api/rawrender", list(
  code = code, spec = list(), pinId = "../P1", width = 120, height = 80, dpi = 72
))
ok("rawrender 非法 pinId 返回 400", identical(r$status, 400L) && isFALSE(r$json$ok))
ok("rawrender 非法 pinId 不改写 state$raw_data", identical(STATE$raw_data, before_raw))

# 5) 快照缺失：回退到 spec 解析
r <- call_api("/api/pins/save-code", list(
  code = "ggplot(df, aes(class, hwy)) + geom_point()", label = "无快照代码图",
  packages = list("ggplot2"), source = list(type = "none"),
  renderOpts = list(width = 240, height = 160, dpi = 72)
))
ok("保存无数据源代码图", identical(r$status, 200L))
fallback_pin <- r$json$id
ok("无数据源条目不写快照", !file.exists(Pins$data_path(fallback_pin)))
r <- call_api("/api/rawrender", list(
  code = "ggplot(df, aes(class, hwy)) + geom_point()",
  spec = list(data = list(source = list(type = "dataset", name = "mpg"))),
  pinId = fallback_pin, width = 240, height = 160, dpi = 72
))
ok("rawrender 快照缺失：回退到 spec 解析成功",
   identical(r$status, 200L) && isTRUE(r$json$ok))
ok("rawrender 快照缺失：回退 spec 解析且不写共享 raw_data",
   identical(STATE$raw_data, sentinel))

# 6) 快照读取失败：回退到 spec 解析
writeBin(charToRaw("not an rds"), Pins$data_path(code_pin))
r <- call_api("/api/rawrender", list(
  code = "ggplot(df, aes(class, hwy)) + geom_point()",
  spec = list(data = list(source = list(type = "dataset", name = "mpg"))),
  pinId = code_pin, width = 240, height = 160, dpi = 72
))
ok("rawrender 快照损坏：回退到 spec 解析成功",
   identical(r$status, 200L) && isTRUE(r$json$ok))
# 恢复有效快照供 /pins/open 测试
saveRDS(saved, Pins$data_path(code_pin))

# 7) 兼容旧测试的 list 型 state（值语义）：route 内赋值的 raw_data 也要生效
STATE_LIST <- as.list(STATE)
STATE_LIST$raw_data <- NULL
app_list <- ggspec_api_app(STATE_LIST)
tmp <- tempfile()
writeLines(jsonlite::toJSON(list(
  code = code, spec = list(data = list(source = list(type = "none"))),
  pinId = code_pin, width = 240, height = 160, dpi = 72
), auto_unbox = TRUE), tmp, useBytes = TRUE)
con <- file(tmp, open = "rb")
res_list <- app_list$call(list(
  PATH_INFO = "/api/rawrender", REQUEST_METHOD = "POST", QUERY_STRING = "",
  HTTP_HOST = "127.0.0.1:4321", CONTENT_TYPE = "application/json", .bodyData = con
))
close(con); unlink(tmp)
json_list <- tryCatch(jsonlite::fromJSON(rawToChar(res_list$body), simplifyVector = FALSE),
                      error = function(e) NULL)
ok("rawrender pinId 对 list 型 state 也生效",
   identical(as.integer(res_list$status), 200L) && isTRUE(json_list$ok))

cat("\n-- P1-8 /api/pins/open 恢复快照与元数据 --\n")
STATE$raw_data <- NULL
r <- call_api("/api/pins/open", list(id = code_pin))
ok("pins/open 代码图返回 200", identical(r$status, 200L) && isTRUE(r$json$ok))
ok("pins/open 返回 type=code", identical(r$json$type, "code"))
ok("pins/open 返回保存的数据元信息 data(mode/source/prep)",
   is.list(r$json$data) && identical(r$json$data$mode, "snapshot") &&
     identical(r$json$data$source$type, "user") && identical(r$json$data$source$id, uid2) &&
     "prep" %in% names(r$json$data))
ok("pins/open 返回 hasSnapshot=TRUE", isTRUE(r$json$hasSnapshot))
ok("pins/open 把快照恢复到 state$raw_data",
   is.data.frame(STATE$raw_data) && isTRUE(all.equal(STATE$raw_data, saved)))
r <- call_api("/api/pins/open", list(id = "P99999"))
ok("pins/open 不存在的条目返回 404", identical(r$status, 404L))

## ---- P1-12 MedSuite 结果契约 API ---------------------------------------------
cat("\n-- P1-12 POST /api/contract --\n")
spec <- list(
  data = list(source = list(type = "dataset", name = "mpg")),
  layers = list(list(geom = "point",
                     aes = list(x = list(map = "displ"), y = list(map = "hwy")),
                     params = list(), stat = ""))
)
r <- call_api("/api/contract", list(
  title = "mpg 散点图",
  files = list("figure.png"),
  code = "ggplot(mpg, aes(displ, hwy)) + geom_point()",
  spec = spec,
  geoms = list("point"),
  notes = list("回归测试")
))
ok("POST /api/contract 返回 200", identical(r$status, 200L) && isTRUE(r$json$ok))
ok("contract result 使用 ResultSchema v1", identical(r$json$result$schema, GG_CONTRACT_SCHEMA))
ok("contract result 标题传入", identical(r$json$result$title, "mpg 散点图"))
ok("contract result figures 始终为数组（单图）",
   is.list(r$json$result$figures) && length(r$json$result$figures) == 1L)
ok("contract result 带 code 与 spec extras",
   identical(r$json$result$extras$code, "ggplot(mpg, aes(displ, hwy)) + geom_point()") &&
     is.list(r$json$result$extras$spec))
ok("contract issues 为数组且校验通过", is.list(r$json$issues) && length(r$json$issues) == 0L)
r2 <- call_api("/api/contract", list(
  title = "字符串 spec", files = "a.png",
  code = "p <- ggplot(mpg, aes(displ, hwy)) + geom_point()",
  spec = jsonlite::toJSON(spec, auto_unbox = TRUE)
))
ok("contract 接受 spec JSON 字符串与标量 files",
   identical(r2$status, 200L) && isTRUE(r2$json$ok) && length(r2$json$result$figures) == 1L)
r3 <- call_api("/api/contract", list(title = "无图", code = "1"))
ok("contract 缺少 files 返回 400", identical(r3$status, 400L) && isFALSE(r3$json$ok))

cat("\n-- /api/code 不再把准备出错后的残缺代码当成功 --\n")
spec_bad_prep <- list(
  data = list(source = list(type = "dataset", name = "mpg"),
              mutate = list(list(name = "z", expr = "no_such_function_xyz(displ)"))),
  layers = list(list(geom = "point", stat = "", params = list(),
                     aes = list(x = list(map = "displ"), y = list(map = "hwy"))))
)
r_bad_code <- call_api("/api/code", list(spec = spec_bad_prep))
ok("/api/code 遇 prepErrors 明确 400 并带数据准备错误信息",
   identical(r_bad_code$status, 400L) && isFALSE(r_bad_code$json$ok) &&
     grepl("数据准备出错", r_bad_code$json$error %||% "", fixed = TRUE))
spec_ok_prep <- list(
  data = list(source = list(type = "dataset", name = "mpg")),
  layers = list(list(geom = "point", stat = "", params = list(),
                     aes = list(x = list(map = "displ"), y = list(map = "hwy"))))
)
r_ok_code <- call_api("/api/code", list(spec = spec_ok_prep))
ok("/api/code 正常 spec 仍返回 200 与代码", identical(r_ok_code$status, 200L) &&
     isTRUE(r_ok_code$json$ok) && nzchar(r_ok_code$json$code %||% ""))

cat("\n-- 契约路由严格类型 / JSON 对象校验 --\n")
bad_payloads <- list(
  list(title = list(a = "T"), files = list("figure.png")),
  list(files = TRUE),
  list(files = list("figure.png"), snap = 123),
  list(files = list("figure.png"), geoms = 7),
  list(files = list("figure.png"), notes = list(1, 2)),
  list(files = list("figure.png"), code = list("a", "b")),
  list(files = list(a = list("one.png", "two.png"))),
  list(files = list("figure.png"), spec = list(1, 2))
)
bad_ok <- TRUE
for (bp in bad_payloads) {
  rr <- call_api("/api/contract", bp)
  if (!(identical(rr$status, 400L) && isFALSE(rr$json$ok))) bad_ok <- FALSE
}
ok("契约路由拒绝被强转的错误类型（全部 400）", bad_ok)
r_js <- call_api("/api/contract", "hello")
ok("契约路由收到 JSON 字符串 body 返回 400 而非 500",
   identical(r_js$status, 400L) && isFALSE(r_js$json$ok))
r_arr <- call_api("/api/contract", list(1, 2))
ok("所有 API 路由收到非对象 JSON 数组返回 400",
   identical(r_arr$status, 400L) && isFALSE(r_arr$json$ok))
r_empty_arr <- call_api("/api/contract", list())
ok("POST 空 JSON 数组 [] 不能冒充空对象（400）",
   identical(r_empty_arr$status, 400L) && isFALSE(r_empty_arr$json$ok) &&
     grepl("JSON 对象", r_empty_arr$json$error %||% "", fixed = TRUE))
r_spec_arr <- call_api("/api/contract", list(files = list("figure.png"), spec = list()))
ok("contract spec=[] 被拒（400），不是空对象",
   identical(r_spec_arr$status, 400L) && isFALSE(r_spec_arr$json$ok))
r_spec_str_arr <- call_api("/api/contract", list(files = list("figure.png"), spec = "[]"))
ok("contract spec='[]' 字符串同样被拒（400）",
   identical(r_spec_str_arr$status, 400L) && isFALSE(r_spec_str_arr$json$ok))
r_spec_empty_obj <- call_api("/api/contract", list(files = list("figure.png"), spec = "{}"))
ok("contract spec='{}' 合法通过", identical(r_spec_empty_obj$status, 200L) &&
     isTRUE(r_spec_empty_obj$json$ok))

cat("\n-- P1-4 代码图数据快照：缩略图 / 导出 / 导出检查 / 可复现包 --\n")
snap2 <- data.frame(x = 1:6, y = c(4, 8, 6, 10, 12, 9))
uid_s <- DataStore$add(snap2, "导出快照数据")
code_s <- "ggplot(df, aes(x, y)) + geom_point()"
r <- call_api("/api/pins/save-code", list(
  code = code_s, label = "导出用代码图", packages = list("ggplot2"),
  source = list(type = "user", id = uid_s), prep = list(),
  renderOpts = list(width = 320, height = 200, dpi = 72)
))
ok("保存带数据源代码图成功", identical(r$status, 200L) && isTRUE(r$json$ok))
pid_s <- r$json$id
ok("save-code 未提供 pngUrl 时用刚保存的快照生成缩略图",
   file.exists(Pins$thumb_path(pid_s)) && file.info(Pins$thumb_path(pid_s))$size > 0)
r <- call_api("/api/data/delete", list(id = uid_s))
ok("删除代码图依赖的上传数据", identical(r$status, 200L) && is.null(DataStore$info(uid_s)))
spec_none <- list(data = list(source = list(type = "none")), layers = list())
r <- call_api("/api/rawrender", list(code = code_s, spec = spec_none, pinId = pid_s,
                                     width = 320, height = 200, dpi = 72))
ok("原数据已删除：rawrender 仍按 pinId 快照出图",
   identical(r$status, 200L) && isTRUE(r$json$ok))
r <- call_api("/api/export/check", list(spec = spec_none, code = code_s, pinId = pid_s,
                                        width = 600, height = 400, dpi = 300, format = "png"))
ok("原数据已删除：导出检查按 pinId 快照通过",
   identical(r$status, 200L) && isTRUE(r$json$ok) &&
     !any(vapply(r$json$issues %||% list(), function(i) identical(i$level, "fail"), logical(1))))
r <- call_api("/api/export", list(spec = spec_none, code = code_s, pinId = pid_s,
                                  width = 600, height = 400, dpi = 300, format = "png"))
ok("原数据已删除：/api/export 带 pinId 成功生成 PNG",
   identical(r$status, 200L) && isTRUE(r$json$ok) && nzchar(r$json$url %||% "") &&
     file.exists(file.path(STATE$plot_dir, basename(r$json$url))))
r_ctl <- call_api("/api/export", list(spec = spec_none, code = code_s,
                                     width = 600, height = 400, dpi = 300, format = "png"))
ok("对照组：不带 pinId 仍按当前 spec 解析，原数据缺失时明确失败",
   identical(r_ctl$status, 400L) && isFALSE(r_ctl$json$ok))
r <- call_api("/api/bundle", list(spec = spec_none, code = code_s, pinId = pid_s,
                                  width = 600, height = 400, dpi = 300, format = "png"))
ok("原数据已删除：/api/bundle 带 pinId 成功打包",
   identical(r$status, 200L) && isTRUE(r$json$ok) &&
     file.exists(file.path(STATE$plot_dir, basename(r$json$url %||% ""))))
if (identical(r$status, 200L) && isTRUE(r$json$ok)) {
  zp <- file.path(STATE$plot_dir, basename(r$json$url))
  exdir <- file.path(ws, "bundle-pin-check")
  dir.create(exdir, showWarnings = FALSE, recursive = TRUE)
  utils::unzip(zp, exdir = exdir)
  ok("带快照的可复现包含类型化数据与 figure.R",
     file.exists(file.path(exdir, "figure.R")) &&
       (file.exists(file.path(exdir, "data.rds")) || file.exists(file.path(exdir, "data.csv"))))
}
for (ep in c("/api/export", "/api/export/check", "/api/bundle")) {
  rr <- call_api(ep, list(spec = spec_none, code = code_s, pinId = "../P1",
                          width = 320, height = 200, dpi = 72))
  ok(paste("非法 pinId 被拒绝（400）:", ep), identical(rr$status, 400L) && isFALSE(rr$json$ok))
}

cat("\n-- 完整脚本导出也使用 pinId 快照 --\n")
r_script <- call_api("/api/script/export", list(spec = spec_none, code = code_s, pinId = pid_s))
sc_txt <- r_script$json$script %||% ""
ok("原数据已删除：/api/script/export 带 pinId 使用保存快照生成完整脚本",
   identical(r_script$status, 200L) && isTRUE(r_script$json$ok) &&
     nzchar(sc_txt) && !grepl("未选择数据", sc_txt, fixed = TRUE) &&
     grepl("c(4, 8, 6, 10, 12, 9)", sc_txt, fixed = TRUE))
r_script_ctl <- call_api("/api/script/export", list(spec = spec_none, code = code_s))
ok("对照：完整脚本不带 pinId 仍按当前空 spec（不误用快照）",
   identical(r_script_ctl$status, 200L) &&
     grepl("未选择数据|your_data", r_script_ctl$json$script %||% "", perl = TRUE))
r_script_bad <- call_api("/api/script/export", list(spec = spec_none, code = code_s,
                                                  pinId = "../P1"))
ok("完整脚本非法 pinId 返回 400", identical(r_script_bad$status, 400L))

cat("\n-- 损坏/非 data.frame 快照：可见告警，导出拒绝静默换数据 --\n")
uid_c <- DataStore$add(data.frame(mpg = c(35, 40, 45), wt = c(2, 2.5, 3)), "损坏快照测试")
code_c <- "ggplot(df, aes(mpg, wt)) + geom_point()"
r <- call_api("/api/pins/save-code", list(
  code = code_c, label = "坏快照", packages = list("ggplot2"),
  source = list(type = "user", id = uid_c), prep = list(),
  renderOpts = list(width = 240, height = 160, dpi = 72)
))
ok("保存用于损坏测试的代码图", identical(r$status, 200L) && isTRUE(r$json$ok))
pid_c <- r$json$id
saveRDS(1:3, Pins$data_path(pid_c))   # 能 readRDS 但不是 data.frame
spec_mtcars <- list(data = list(source = list(type = "dataset", name = "mtcars")), layers = list())
r <- call_api("/api/rawrender", list(code = code_c, spec = spec_mtcars, pinId = pid_c,
                                    width = 320, height = 200, dpi = 72))
ok("非 data.frame 快照：rawrender 回退 spec 成功但明确带 snapshotWarning",
   identical(r$status, 200L) && isTRUE(r$json$ok) &&
     grepl("快照格式无效|数据快照格式无效", r$json$snapshotWarning %||% ""))
for (ep in c("/api/export", "/api/export/check", "/api/bundle", "/api/script/export")) {
  rr <- call_api(ep, list(spec = spec_mtcars, code = code_c, pinId = pid_c,
                          width = 320, height = 200, dpi = 72))
  ok(paste("快照损坏时拒绝静默改用 mtcars:", ep),
     identical(rr$status, 400L) && isFALSE(rr$json$ok) &&
       grepl("快照不可用|快照格式无效", rr$json$error %||% ""))
}
# 内容损坏（连 RDS 都无法解析）同样拒绝导出
writeBin(charToRaw("not an rds"), Pins$data_path(pid_c))
rr <- call_api("/api/export", list(spec = spec_mtcars, code = code_c, pinId = pid_c,
                                  width = 320, height = 200, dpi = 72))
ok("RDS 字节损坏：导出返回 400 而非使用当前 mtcars",
   identical(rr$status, 400L) && isFALSE(rr$json$ok))

cat("\n-- P2-5 导入取消路由释放临时文件 --\n")
imp <- import_upload("cancel.csv", "csv", jsonlite::base64_enc(charToRaw("a,b\n1,2\n")))
imp_path <- IMPORT_STATE$sessions[[imp$token]]$path
ok("取消前上传临时文件存在", file.exists(imp_path))
r <- call_api("/api/import/cancel", list(token = imp$token))
ok("POST /api/import/cancel 删除临时文件并移除会话",
   identical(r$status, 200L) && isTRUE(r$json$ok) &&
     !file.exists(imp_path) && is.null(IMPORT_STATE$sessions[[imp$token]]))
r <- call_api("/api/import/cancel", list(token = imp$token))
ok("重复取消幂等返回 ok", identical(r$status, 200L) && isTRUE(r$json$ok))

cat(sprintf("\n===== 复查 API 回归测试: %d 通过 / %d 失败 =====\n", pass, fail))
quit(status = if (fail > 0) 1 else 0)
