//
//  HomeLayoutDefaults.swift
//  Kline
//
//  首页内置默认布局配置（JSON 文本）。
//  布局方案统一固定为方案 B，仅保留 B 档位配置。
//

let homeLayoutDefaultsJSON = """
{
  "schemaVersion": 1,
  "page": "home",
  "default": "B",
  "layouts": {
    "B": {
      "title": "B · 横滑入口 + 卡片网格（默认）",
      "shortTitle": "B",
      "root": {
        "type": "vstack",
        "spacing": 0,
        "children": [
          {
            "type": "widget",
            "name": "home.header"
          },
          {
            "type": "divider"
          },
          {
            "type": "widget",
            "name": "home.quickEntryRow"
          },
          {
            "type": "scroll",
            "axis": "vertical",
            "showsIndicators": true,
            "padding": {
              "top": 16,
              "leading": 16,
              "bottom": 16,
              "trailing": 16
            },
            "spacing": 12,
            "children": [
              {
                "type": "card",
                "title": "大盘概览",
                "child": {
                  "type": "widget",
                  "name": "home.marketOverview",
                  "params": {
                    "compact": false
                  }
                }
              },
              {
                "type": "hstack",
                "alignment": "top",
                "spacing": 12,
                "children": [
                  {
                    "type": "frame",
                    "maxWidth": "infinity",
                    "alignment": "top",
                    "child": {
                      "type": "card",
                      "title": "我的自选",
                      "child": {
                        "type": "widget",
                        "name": "home.favorites",
                        "params": {
                          "compact": false,
                          "showsSparkline": true
                        }
                      }
                    }
                  },
                  {
                    "type": "frame",
                    "maxWidth": "infinity",
                    "alignment": "top",
                    "child": {
                      "type": "card",
                      "title": "模拟账户",
                      "child": {
                        "type": "widget",
                        "name": "home.simSummary",
                        "params": {
                          "compact": false
                        }
                      }
                    }
                  }
                ]
              },
              {
                "type": "card",
                "title": "涨幅榜",
                "child": {
                  "type": "widget",
                  "name": "home.topGainers",
                  "params": {
                    "style": "list",
                    "compact": false
                  }
                }
              }
            ]
          }
        ]
      }
    }
  }
}
"""
