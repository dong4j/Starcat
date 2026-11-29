//
//  SidebarSemanticIconStyle.swift
//  Starcat
//
//  侧栏语义色图标：未选中保留品牌/分类色；选中时跟系统蓝底反成白色。
//
//  设计约束：
//  - 必须走 `ShapeStyle.resolve(backgroundProminence)`，不能手写 `selection == item`。
//    macOS List 蓝底高亮与 binding 写入不同步（按下即高亮、抬起才写 binding；
//    切换 section 重建时还会让旧行卡在「选中白」直到数据加载触发重绘）。
//  - 明暗主题的侧栏选中条都是强调色蓝底，行文字已经是白色。语义色留在这块蓝底上
//    会糊掉（时间线 / 建议的蓝、发行版的青、关注的深红），所以两种主题选中都反白。
//

import SwiftUI

/// 侧栏图标色：未选中用语义色；选中蓝底时明暗主题都反成白色。
struct SidebarSemanticIconStyle: ShapeStyle {
    let semanticColor: Color

    func resolve(in environment: EnvironmentValues) -> some ShapeStyle {
        if environment.backgroundProminence == .increased {
            return AnyShapeStyle(.white)
        }
        return AnyShapeStyle(semanticColor)
    }
}
