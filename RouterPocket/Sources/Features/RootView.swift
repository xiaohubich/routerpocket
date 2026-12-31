import SwiftUI

struct RootView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            if store.locked && store.useBiometricLock && !store.profiles.isEmpty {
                LockView()
            } else if !store.isLoggedIn {
                ConnectView()
            } else {
                MainTabs()
            }
        }
        .preferredColorScheme(.dark)
        .task {
            if store.useBiometricLock && store.locked {
                await store.unlockWithBiometrics()
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background && store.useBiometricLock {
                store.locked = true
            } else if phase == .active && store.useBiometricLock && store.locked {
                Task { await store.unlockWithBiometrics() }
            }
        }
    }
}

struct MainTabs: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        TabView {
            DashboardView()
                .tabItem { Label("概览", systemImage: "gauge") }
            DevicesView()
                .tabItem { Label("设备", systemImage: "desktopcomputer") }
            ServicesView()
                .tabItem { Label("服务", systemImage: "bolt.horizontal.circle") }
            FileManagerView()
                .tabItem { Label("文件", systemImage: "folder") }
            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape") }
        }
        .tint(Theme.accent)
        .task {
            await store.autoConnect()
        }
    }
}

struct LockView: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 54))
                .foregroundStyle(Theme.accent)
            Text("已锁定")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.white)
            Text("使用面容 ID / 触控 ID 解锁路由器控制台")
                .font(.system(size: 13))
                .foregroundStyle(Theme.textSecondary)
            Button("解锁") {
                Task { await store.unlockWithBiometrics() }
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
            .foregroundStyle(.black)
        }
        .padding(32)
    }
}
