# 跨语言互通验证：把三个 R/Node 工具产出的契约结果写成 JSON，
# 交给 medstat 的报告层渲染，确认"同一份契约"真的能互通。
`%||%` <- function(a, b) if (is.null(a)) b else a
source("R/contract.R")
library(jsonlite)

out <- list()

# 1) Glyph：图为主，无统计表
out[["glyph"]] <- gg_contract_result(
  title = "年龄 vs 收缩压（按组别着色）",
  files = c("plot_1.png"),
  code = 'ggplot(df, aes(年龄, 收缩压, color = 组别)) + geom_point()',
  spec = list(geom = "point", x = "年龄", y = "收缩压", color = "组别"),
  snap = "snap-17f4bada", geoms = c("point")
)

# 2) Meta：表为主，文献数据无快照
out[["meta"]] <- list(
  schema = "medsuite.result/1", tool = "meta", method = "meta_effect",
  title = "OR 合并效应（8 项研究）", n = 8L, snap = NULL, snap_hash = NULL,
  premise = list(), rows = list(),
  tables = list(list(
    caption = "表 1　OR 合并效应",
    columns = c("模型", "效应量", "95%CI", "显著性"),
    rows = list(c("随机效应", "1.42", "1.18 – 1.71", "P<0.001"))
  )),
  figures = list(), notes = list("共纳入 8 项研究。"), extras = list()
)

# 3) 预测模型：表 + 校准参数
out[["clinmodel"]] <- list(
  schema = "medsuite.result/1", tool = "clinmodel", method = "pred_logit",
  title = "Logistic 预测模型（AUC 0.752）", n = NULL, snap = NULL,
  snap_hash = "abc123def456", premise = list(), rows = list(),
  tables = list(
    list(caption = "表 1　模型摘要", columns = c("指标", "值"),
         rows = list(c("AUC（表观）", "0.781"), c("Brier", "0.152"))),
    list(caption = "表 2　模型系数", columns = c("变量", "OR", "95%CI", "显著性"),
         rows = list(c("年龄", "1.032", "1.014 – 1.050", "P<0.001")))
  ),
  figures = list(), notes = list("纳入 3 个变量。"), extras = list()
)

dir.create("../medstat/medstat/build/crosscheck", showWarnings = FALSE, recursive = TRUE)
for (nm in names(out)) {
  p <- file.path("../medstat/medstat/build/crosscheck", paste0(nm, ".json"))
  writeLines(toJSON(out[[nm]], auto_unbox = TRUE, null = "null", na = "null",
                    digits = NA), p)
  cat("写出", basename(p), "\n")
}
