import Foundation
import JavaScriptCore

func expect(_ value: @autoclosure () -> Bool, _ message: String) {
    guard value() else { fatalError(message) }
}

let root = URL(fileURLWithPath: "/tmp/hostgpu-core-test")
let paths = MonitorPaths(root: root)
expect(paths.data.path == "/tmp/hostgpu-core-test/data", "Data must be outside the movable app bundle")
expect(paths.logs.path == "/tmp/hostgpu-core-test/logs", "Logs must have their own folder")
expect(MonitorNavigation.isInternal(URL(string: "http://127.0.0.1:8090/system/host-2")!), "Any configured host detail must remain in app")
expect(MonitorNavigation.isInternal(URL(string: "http://127.0.0.1:8090/settings/tokens")!), "Settings must remain in app")
expect(!MonitorNavigation.isInternal(URL(string: "http://127.0.0.1:8091/")!), "Other local services must not be embedded")
expect(!MonitorNavigation.isInternal(URL(string: "https://example.org/")!), "External websites must not be embedded")
expect(!MonitorNavigation.isInternal(URL(string: "file:///etc/passwd")!), "Local files must not be embedded")
expect(!MonitorNavigation.isInternal(URL(string: "http://127.0.0.1.example.org:8090/")!), "Hostname prefixes must not pass the origin check")
print("PASS: persistent paths and navigation boundaries")

let authData = try JSONSerialization.data(withJSONObject: [
    "token": "local-session-token",
    "record": ["email": "admin@gpu-monitor.local", "name": "quoted \" name </script>"]
])
let script = try MonitorSession.bootstrapScript(from: authData)
let context = JSContext()!
context.evaluateScript("var location={origin:'http://127.0.0.1:8090'}; var stored={}; var localStorage={setItem:(k,v)=>stored[k]=v};")
context.evaluateScript(script)
expect(context.exception == nil, "Auto-login bootstrap must be valid JavaScript even with quoted account data")
let stored = context.objectForKeyedSubscript("stored")!.toDictionary()!["pocketbase_auth"] as! String
let saved = try JSONSerialization.jsonObject(with: Data(stored.utf8)) as! [String: Any]
expect(saved["token"] as? String == "local-session-token", "Session must exist before the dashboard boots")
expect((saved["record"] as? [String: String])?["name"] == "quoted \" name </script>", "Account data must not be interpolated as executable code")
context.evaluateScript("location.origin='https://example.org'; stored={};")
context.evaluateScript(script)
expect(context.objectForKeyedSubscript("stored")!.toDictionary()!.isEmpty, "Never expose local session data to external pages")
do {
    _ = try MonitorSession.bootstrapScript(from: Data("{}".utf8))
    fatalError("Malformed authentication responses must be rejected")
} catch {}
print("PASS: pre-page automatic login and origin restriction")

let themeContext = JSContext()!
themeContext.evaluateScript("""
var location={origin:'http://127.0.0.1:8090'};
var window=this; var styles={}; var classes=new Set(['light']);
var root={dataset:{},classList:{add:x=>classes.add(x),remove:(...xs)=>xs.forEach(x=>classes.delete(x)),contains:x=>classes.has(x)}};
var document={documentElement:root,head:{appendChild:x=>styles[x.id]=x},getElementById:id=>styles[id]||null,
 createElement:()=>({id:'',textContent:'',remove:function(){delete styles[this.id]}})};
var localStorage={getItem:()=> 'light',setItem:()=>{throw Error('Original theme preference must not be changed')}};
var matchMedia=()=>({matches:false});
var MutationObserver=function(){this.observe=()=>{};this.disconnect=()=>{}};
""")
themeContext.evaluateScript(try MonitorTheme.neon.webScript(css: "body { color: cyan; } /* quoted ' style */"))
expect(themeContext.exception == nil, "Neon theme must install without JavaScript errors")
expect(themeContext.evaluateScript("classes.has('dark') && root.dataset.hostgpuTheme==='neon' && Object.keys(styles).length===1")!.toBool(), "Neon mode must apply one stylesheet and dark controls")
themeContext.evaluateScript(try MonitorTheme.original.webScript(css: ""))
expect(themeContext.exception == nil, "Switching back must work without altering existing preferences")
expect(themeContext.evaluateScript("classes.has('light') && !classes.has('dark') && Object.keys(styles).length===0 && !root.dataset.hostgpuTheme")!.toBool(), "Original mode must remove neon CSS and restore the original color scheme")
themeContext.evaluateScript("location.origin='https://example.org'")
themeContext.evaluateScript(try MonitorTheme.neon.webScript(css: "body{}"))
expect(themeContext.evaluateScript("Object.keys(styles).length===0")!.toBool(), "Theme scripts must leave external pages alone")
print("PASS: reversible neon theme, original preferences and origin restriction")
