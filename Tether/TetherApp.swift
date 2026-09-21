//
//  TetherApp.swift
//  Tether
//
//  Created by knc on 28.07.26.
//

import SwiftUI

@main
struct TetherApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(model: model)
        } label: {
            Image("TetherIcon")
                .renderingMode(.template)
        }
        .menuBarExtraStyle(.window)

        // One log window per process id, opened on demand from a row's menu.
        WindowGroup(id: "log", for: UUID.self) { $id in
            LogView(model: model, processID: id)
        }
        .defaultSize(width: 640, height: 420)
    }
}
