//
//  PowerNotchWidgetsBundle.swift
//  PowerNotchWidgets
//
//  WidgetKit entry point for PowerNotch Desktop Widgets.
//

import SwiftUI
import WidgetKit

@main
struct PowerNotchWidgetsBundle: WidgetBundle {
    var body: some Widget {
        PowerNotchAIUsageWidget()
        PowerNotchAIUsageSingleProviderWidget()
    }
}
