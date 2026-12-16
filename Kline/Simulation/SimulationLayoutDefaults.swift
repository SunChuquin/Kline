//
//  SimulationLayoutDefaults.swift
//  Kline
//
//  模拟页内置默认布局配置（JSON 文本）。
//  布局方案统一固定为方案 B，仅保留 B 档位配置。
//

let simulationLayoutDefaultsJSON = """
{
  "schemaVersion": 1,
  "page": "simulation",
  "default": "B",
  "layouts": {
    "B": {
      "title": "B · 账户卡片 + 模块宫格",
      "shortTitle": "B",
      "root": {
        "type": "vstack",
        "spacing": 0,
        "children": [
          {
            "type": "widget",
            "name": "sim.topBar",
            "params": {
              "title": "模拟交易",
              "hint": "点账户卡进入该账户，点模块卡进入明细",
              "entries": [
                "condOrder",
                "strategyFormula",
                "trainingRecord",
                "wallet"
              ]
            }
          },
          {
            "type": "scroll",
            "axis": "vertical",
            "showsIndicators": false,
            "spacing": 0,
            "children": [
              {
                "type": "widget",
                "name": "sim.accountCards"
              },
              {
                "type": "widget",
                "name": "sim.moduleGrid"
              }
            ]
          },
          {
            "type": "widget",
            "name": "sim.bottomActionBar",
            "params": {
              "hint": "模块卡只放摘要与快捷动作，明细进入全屏列表"
            }
          }
        ]
      }
    }
  }
}
"""
