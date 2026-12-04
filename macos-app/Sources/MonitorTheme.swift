import Foundation

enum MonitorTheme: String {
    case neon
    case original

    static var current: MonitorTheme {
        MonitorTheme(rawValue: UserDefaults.standard.string(forKey: "HostGPUTheme") ?? "neon") ?? .neon
    }

    func webScript(css: String) throws -> String {
        let payload = try JSONSerialization.data(withJSONObject: ["enabled": self == .neon, "css": css])
        let literal = String(decoding: payload, as: UTF8.self)
        return """
        (() => {
          if (location.origin !== 'http://127.0.0.1:8090') return;
          const config = \(literal);
          const root = document.documentElement;
          const existing = document.getElementById('hostgpu-neon-theme');
          if (window.hostgpuThemeObserver) {
            window.hostgpuThemeObserver.disconnect();
            delete window.hostgpuThemeObserver;
          }
          if (!config.enabled) {
            if (existing) existing.remove();
            delete root.dataset.hostgpuTheme;
            const saved = localStorage.getItem('ui-theme') || 'system';
            const dark = saved === 'dark' || (saved === 'system' && matchMedia('(prefers-color-scheme: dark)').matches);
            root.classList.remove('light', 'dark');
            root.classList.add(dark ? 'dark' : 'light');
            return;
          }
          const style = existing || document.createElement('style');
          style.id = 'hostgpu-neon-theme';
          style.textContent = config.css;
          if (!existing) document.head.appendChild(style);
          root.dataset.hostgpuTheme = 'neon';
          const keepDark = () => {
            if (!root.classList.contains('dark') || root.classList.contains('light')) {
              root.classList.remove('light');
              root.classList.add('dark');
            }
          };
          keepDark();
          window.hostgpuThemeObserver = new MutationObserver(keepDark);
          window.hostgpuThemeObserver.observe(root, {attributes:true, attributeFilter:['class']});
        })();
        """
    }
}
