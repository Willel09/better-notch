import Foundation

/// The single place where modules are registered. Order = default tab order.
@MainActor
enum ModuleList {
    static func make() -> [NotchModule] {
        [
            DashboardModule(),
            MediaModule(),
            CalendarModule(),
            TasksModule(),
            WeatherModule(),
            SystemMonitorModule(),
            DeviceBatteryModule(),
            ShelfModule(),
            LiveActivitiesModule(), // Core/LiveActivitiesTab.swift
            DropActionsModule(),
            ClipboardModule(),
            AIAgentsModule(),
            AIUsageModule(),
            CodeHostingModule(),
            WindowSnapModule(),
            QuickTogglesModule(),
            TimerModule(),
            ScratchpadModule(),
            HUDModule(),
            CommandBarModule(),
            ScreenTimeModule(),
            WellbeingModule(),
            TranslateModule(),
            UtilitiesModule(),
            CaptureModule(),
            CameraModule(),
            MixerModule(),
            QuitGuardModule(),
            MouseModule(),
            SwitcherModule(),
            SnippetsModule(),
            HomebrewModule(),
            TodayModule(),
            DisplaysModule(),
            UpdatesModule(),
            RadialModule(),
            CleaningModule(),
        ]
    }
}
