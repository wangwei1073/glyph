# 结果契约（ResultSchema v1）适配层测试
#
# 运行：Rscript tests/test-contract.R
# （直接 source R/ 下的依赖，不安装包，便于 CI 与本地快速验证）

# ---- 载入依赖（与运行时一致的最小集合）----
`%||%` <- function(a, b) if (is.null(a)) b else a
source("R/contract.R")

fail <- 0L
pass <- 0L
chk <- function(name, cond) {
  if (isTRUE(cond)) {
    pass <<- pass + 1L
    cat(sprintf("  ok   %s\n", name))
  } else {
    fail <<- fail + 1L
    cat(sprintf("  FAIL %s\n", name))
  }
}

cat("契约适配层自测（Glyph）\n")

SPEC <- list(geom = "point", x = "年龄", y = "收缩压",
             color = "组别", dataset = "RCT 基线数据")

# 1. 基本转换
r <- gg_contract_result(
  title = "年龄 vs 收缩压（按组别着色）",
  files = c("plot_1.png"),
  code = 'ggplot(df, aes(年龄, 收缩压, color = 组别)) + geom_point()',
  spec = SPEC, snap = "snap-17f4bada", geoms = c("point")
)
chk("合契约（无 FATAL）", sum(grepl("^FATAL:", gg_contract_validate(r))) == 0L)
chk("顶层字段齐全", identical(r$schema, "medsuite.result/1") &&
      identical(r$tool, "glyph") &&
      identical(r$method, "plot_point") &&
      nzchar(r$title))
chk("figures 非空", length(r$figures) == 1L)

# 关键：数组字段必须序列化成 JSON 数组。
# jsonlite 的 auto_unbox=TRUE 会把长度为 1 的原子向量降成标量，
# 若 figures 用 character 向量，「只有一张图」时会变成 "a.png" 而不是
# ["a.png"]，消费方（Python/JS）便把它当字符串处理。故 R 侧一律用 list()。
chk("figures 序列化成 JSON 数组", {
  js <- jsonlite::toJSON(r, auto_unbox = TRUE, null = "null", na = "null", digits = NA)
  grepl('"figures":\\["', js, perl = TRUE)
})
chk("单条 notes 也序列化成数组", {
  r1 <- gg_contract_result("图", "a.png", notes = "只有一条说明")
  js <- jsonlite::toJSON(r1, auto_unbox = TRUE, null = "null", na = "null", digits = NA)
  grepl('"notes":\\["', js, perl = TRUE)
})
chk("代码写进 extras.code", grepl("geom_point", r$extras$code))
chk("图形要素表存在且列数为 2", length(r$tables) == 1L &&
      length(r$tables[[1]]$columns) == 2L)
chk("表内单元格全是字符串",
    all(vapply(r$tables[[1]]$rows, function(x) all(vapply(x, is.character, logical(1))),
               logical(1))))

# 2. 无 spec 时不崩，且没有表（契约允许空数组）
r2 <- gg_contract_result("仅图", "a.png", geoms = c("bar"))
chk("无 spec 时 tables 为空数组", identical(r2$tables, list()))
chk("无 spec 结果仍合契约", gg_contract_conforming(r2))

# 3. 多图（一次出多张）
r3 <- gg_contract_result("组合图", c("a.png", "b.png", "c.png"), geoms = c("line"))
chk("多图全部保留", length(r3$figures) == 3L)

# 4. 无图必须拒绝
err <- tryCatch({ gg_contract_result("空", character(0)); NULL },
                error = function(e) e)
chk("没有图时报错", !is.null(err))

# 5. 校验器规则
chk("校验器发现行数不匹配",
    any(grepl("^FATAL:.*列",
              gg_contract_validate(list(method = "plot", title = "t",
                tables = list(list(columns = c("a", "b"), rows = list(c("1")))),
                figures = "x.png")))))
chk("校验器发现缺图", any(grepl("必须含至少一张图",
    gg_contract_validate(list(method = "plot", title = "t", tables = list())))))
chk("数字单元格只告警",
    { p <- gg_contract_validate(list(method = "m", title = "t",
        tables = list(list(columns = "a", rows = list(list(1.5)))),
        figures = "x.png"))
      any(grepl("^WARN:", p)) && gg_contract_conforming(list(method = "m", title = "t",
        tables = list(list(columns = "a", rows = list(list(1.5)))),
        figures = "x.png")) })

# 6. 默认标题
chk("无标题时给出默认名",
    identical(gg_contract_result("", "a.png")$title, "自定义图形"))

cat(sprintf("\n通过 %d/%d\n", pass, pass + fail))
if (fail > 0L) quit(status = 1L)
