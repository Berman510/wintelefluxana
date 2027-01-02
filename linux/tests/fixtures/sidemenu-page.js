// A stand-in for what Steam's interface has of the quick access menu, for test_sidemenu.py. Written for LTFA after what was seen on a
// SteamOS PC: one hidden page holds React's tree and draws into windows of their own; the list of tabs is kept by useMemo and given to
// two components, the bar of icons and the contents; a tab can be opened only when it is in that list; a closed menu stays drawn, and
// the contents of a tab stay for a while after it was left. Nothing in it is Steam's code.
"use strict";
window.standIn = (() => {
  const React = load("react"), { createRoot } = load("react-dom/client"), { createPortal, flushSync } = load("react-dom");
  const { createElement: h, useCallback, useContext, useEffect, useLayoutEffect, useMemo, useRef, useState, useSyncExternalStore } = React;
  const how = new URLSearchParams(location.search);          // what is another in "a newer Steam"
  const Nav = React.createContext(null);

  // ---- the store, as window.SteamUIStore gives it
  const heard = new Set();
  const changed = () => { for (const one of [...heard]) one(); };
  const use = (read) => useSyncExternalStore((one) => { heard.add(one); return () => heard.delete(one); }, read);
  const store = {
    m_eQuickAccessTab: 4, open: false, feature: 0, windows: 0,
    GetQuickAccessTab() { return this.m_eQuickAccessTab; },
    SetQuickAccessTab(key) { if (this.m_eQuickAccessTab !== key) { this.m_eQuickAccessTab = key; changed(); } },
    OpenQuickAccessMenu(key) { this.SetQuickAccessTab(key); this.open = true; changed(); },
  };

  // ---- Steam's component for what a controller can go to: A is the event vgp_onok, B is vgp_oncancel
  function Focusable(props) {
    const { "flow-children": flow, onActivate, onCancel, focusClassName, focusWithinClassName, className, focusable, preferredFocus, onOKButton,
      onCancelButton, navEntryPreferPosition, children, ...rest } = props;
    if (useContext(Nav) === null) throw new Error("outside of a navigation tree");
    if (how.has("picky") && focusClassName) throw new Error("focusClassName is now another thing");
    if (how.has("pickier") && className?.startsWith("ltfa")) throw new Error("already before there is a button");
    const own = useRef(null), ok = onOKButton ?? onActivate, back = onCancelButton ?? onCancel;
    useEffect(() => {
      const element = own.current, all = [["vgp_onok", ok], ["vgp_oncancel", back]].filter(([, action]) => action);
      const listeners = all.map(([name, action]) => [name, (event) => { if (action(event) !== false) { event.stopPropagation(); event.preventDefault(); } }]);
      for (const [name, one] of listeners) element.addEventListener(name, one);
      return () => { for (const [name, one] of listeners) element.removeEventListener(name, one); };
    });
    const can = focusable ?? Boolean(ok);
    return h("div", { ...rest, ref: own, onClick: rest.onClick ?? onActivate, tabIndex: can ? 0 : undefined, "data-focus-class": focusClassName,
      className: [className, "Panel", can && "Focusable"].filter(Boolean).join(" ") }, children);
  }

  // ---- the menu
  const icon = (d) => h("svg", { viewBox: "0 0 24 24", width: 24, height: 24, fill: "none", stroke: "currentColor", strokeWidth: 2 }, h("path", { d }));
  const ICONS = { 1: "M4 12h16", 0: "M12 4v16", 3: "M4 4h16v16H4z", 4: "M5 12a7 7 0 1 0 14 0a7 7 0 1 0-14 0", 5: "M4 20L20 4", 7: "M4 8h16M4 16h16", 6: "M4 4l16 16" };
  const NAMES = { 1: "Remote Play Together", 0: "Notifications", 3: "Friends", 4: "Quick Settings", 5: "Performance", 7: "Soundtracks", 6: "Help" };
  const button = (key, text) => h(Focusable, { key, role: "button", className: "steam-button", onActivate: () => {} }, text);

  function makeTabs(feature) {
    const keys = feature % 2 ? [0, 3, 4, 5, 7, 6] : [1, 0, 3, 4, 5, 7, 6];
    return keys.map((key) => ({ key, tab: icon(ICONS[key]), title: h(React.Fragment, {}), strTitle: NAMES[key], ...(key === 3 ? { eFeature: 3 } : {}),
      panel: h("div", { className: "steam-page" }, h("h2", {}, NAMES[key]), button("a", `${NAMES[key]}, first`), button("b", "second")),
      vrPopupSize: { w: 1, h: 1 }, vrLocation: "quick-access-menu" }));
  }

  function BarEntry({ tab, selected }) {
    const open = useCallback(() => { if (!selected) store.OpenQuickAccessMenu(tab.key); }, [selected, tab.key]);
    if (how.has("strict") && !tab.newThing && !(tab.key in NAMES)) throw new Error("a tab of Steam's own has newThing");
    if (how.has("shy") && selected && !(tab.key in NAMES)) throw new Error("not one that can be open");
    if (how.has("plain")) return h("div", { role: "tab", id: `quickaccess_tab_${tab.key}`, "aria-selected": selected, className: `entry${selected ? " selected" : ""}`, onClick: open }, tab.tab);
    return h(Focusable, { role: "tab", id: `quickaccess_tab_${tab.key}`, "aria-label": tab.strTitle, "aria-controls": `quickaccess_content_${tab.key}`,
      "aria-selected": selected, focusable: true, className: `entry${selected ? " selected" : ""}`, onFocus: open, onActivate: selected ? undefined : open,
      preferredFocus: selected }, tab.tab);
  }
  function Bar({ tabs, activeTab, vr }) {
    useEffect(() => { standIn.bars += 1; return () => { standIn.bars -= 1; }; }, []);
    return h(Focusable, { role: how.has("renamed") ? "menubar" : "tablist", "aria-orientation": vr ? "horizontal" : "vertical", className: "bar", "flow-children": "column",
      preferredFocus: true }, tabs.map((tab) => h(BarEntry, { key: String(tab.key), tab, selected: activeTab == tab.key })));
  }
  function Page({ tab, active }) {
    if (how.has("shypage") && active && !(tab.key in NAMES)) throw new Error("not one that can be open");
    const [stays, setStays] = useState(active), drawn = active || stays;
    useEffect(() => { if (active) { setStays(true); return undefined; } const timer = setTimeout(() => setStays(false), 300000); return () => clearTimeout(timer); }, [active]);
    return h("div", { className: `page${active ? " active" : ""}` }, tab.title,
      h(Focusable, { role: "tabpanel", id: `quickaccess_content_${tab.key}`, className: "scroll" }, drawn && tab.panel));
  }
  const Slot = React.memo(({ tab, activeTab, bMenuVisible }) => h(Page, { tab, active: tab.key == activeTab && bMenuVisible }));
  function Contents({ tabs, activeTab, visible, bMenuVisible = visible }) {
    const [last] = useState(() => ({ key: activeTab }));
    useEffect(() => { last.key = activeTab; }, [activeTab, last]);
    const [late, setLate] = useState(activeTab);                                        // the page comes with a second drawing, at once after the first
    useLayoutEffect(() => setLate(activeTab), [activeTab]);
    return h("div", { className: "contents" }, tabs.map((tab) => h(Slot, { key: String(tab.key), tab, activeTab: how.has("late") ? late : activeTab, bMenuVisible })));
  }
  function Menu() {
    const feature = use(() => store.feature), open = use(() => store.open), wanted = use(() => store.m_eQuickAccessTab);
    const tabs = useMemo(() => { const made = makeTabs(feature); return how.has("frozen") ? Object.freeze(made) : made; }, [feature]);
    const activeTab = tabs.some((tab) => tab.key === wanted) ? wanted : tabs[0].key;
    const names = how.has("other") ? { entries: tabs, activeTab } : { tabs, activeTab };
    if (how.has("other")) return h(Nav.Provider, { value: 1 }, h("div", {}, h(({ entries }) => `${entries.length} entries`, names)));
    return h(Nav.Provider, { value: 1 }, h("div", { className: `menu${open ? " open" : ""}` }, h(Bar, { ...names, vr: false }), h(Contents, how.has("noprop") ? { ...names, visible: open } : { ...names, bMenuVisible: open })));
  }

  class Boundary extends React.Component {          // as Steam has one: without ours, an error in a tab would end here
    constructor(props) { super(props); this.state = { failed: false }; }
    static getDerivedStateFromError() { return { failed: true }; }
    componentDidCatch(error) { standIn.errors.push(String(error)); }
    render() { return this.state.failed ? h("div", { className: "steam-broke" }, "Something went wrong") : this.props.children; }
  }
  function Window({ number }) {
    const [body, setBody] = useState(null);
    useEffect(() => {
      const opened = window.open("about:blank", "_blank", "popup,width=420,height=760");
      opened.document.title = `QuickAccess_uid${number}`;
      const style = opened.document.createElement("style");
      style.textContent = STYLE;
      opened.document.head.append(style);
      standIn.menu = opened;
      setBody(opened.document.body);
      return () => opened.close();
    }, [number]);
    return body && createPortal(h(Boundary, {}, h(Menu)), body);
  }
  function App() {
    const windows = use(() => store.windows);
    return h("div", {}, h("p", {}, "routes"), windows > 0 && h(Window, { key: windows, number: windows + 1 }));
  }
  const STYLE = `body{margin:0;background:#0e141b;color:#dcdedf;font:16px 'Motiva Sans','DejaVu Sans',sans-serif;overflow:hidden}
.menu{display:flex;height:100vh;visibility:hidden}.menu.open{visibility:visible}.bar{width:56px;background:#171d25;padding-top:8px}
.entry{height:48px;display:flex;align-items:center;justify-content:center;color:#8b929a}.entry.selected{color:#fff;background:#3d4450}
.contents{position:relative;flex:1}.page{position:absolute;inset:0;display:none}.page.active{display:flex;flex-direction:column}
.scroll{overflow-y:auto;flex:1}.steam-page{padding:0 16px}.steam-button{background:#23262e;padding:10px;margin:4px 0}.gpfocus{outline:2px solid #fff}`;

  // ---- a controller: one thing has the focus, up and down go to the next one on the screen
  const controller = {
    at: null,
    can() { return [...standIn.menu.document.querySelectorAll(".Focusable")].filter((e) => e.checkVisibility({ visibilityProperty: true })); },
    go(element) {
      const old = this.at;
      if (old) old.classList.remove("gpfocus", ...(old.dataset.focusClass ?? "").split(" ").filter(Boolean));
      this.at = element;
      if (element) { element.classList.add("gpfocus", ...(element.dataset.focusClass ?? "").split(" ").filter(Boolean)); element.scrollIntoView({ block: "nearest" }); element.focus(); }
      return element?.textContent ?? "";
    },
    press(name) {
      if (!this.at?.isConnected) this.at = null;
      const inside = this.at?.closest(".bar, .scroll"), all = this.can().filter((e) => !inside || inside.contains(e)), now = all.indexOf(this.at);
      if (name === "down" || name === "up") return this.go(all[Math.max(0, Math.min(all.length - 1, now + (name === "down" ? 1 : -1)))]);
      if (name === "right") return this.go(standIn.menu.document.querySelector(".page.active .Focusable"));
      if (name === "left") return this.go(standIn.menu.document.querySelector(".entry.selected"));
      this.at?.dispatchEvent(new CustomEvent(name === "A" ? "vgp_onok" : "vgp_oncancel", { bubbles: true, cancelable: true, detail: { button: name === "A" ? 1 : 2, source: 0 } }));
      return this.at?.textContent ?? "";
    },
  };

  window.addEventListener("pagehide", () => standIn.menu?.close());
  const root = createRoot(document.getElementById("root"));
  root.render(h(App));
  if (!how.has("nostore")) window.SteamUIStore = { WindowStore: { get GamepadUIMainWindowInstance() { return store.windows ? { MenuStore: store } : null; } } };
  return {
    bars: 0, errors: [], menu: null, store, controller,
    gameMode() { flushSync(() => { store.windows += 1; changed(); }); },                // builds the menu's window, or a new one
    desktopMode() { store.windows = 0; changed(); },
    open() { store.open = true; changed(); this.seen("visible"); },
    close() { if (!how.has("noprop")) { store.open = false; changed(); } this.seen("hidden"); },         // noprop: only the window tells
    seen(state) {                                                                       // as the window of a closed menu was on that PC
      const page = this.menu.document;
      Object.defineProperty(page, "visibilityState", { value: state, configurable: true });
      page.dispatchEvent(new Event("visibilitychange"));
    },
    choose(key) { store.OpenQuickAccessMenu(key); },
    otherTabs() { store.feature += 1; changed(); },                                     // the list is made anew, as when a friend's invitation comes
    entries() { return [...(this.menu?.document.querySelectorAll("[role=tab]") ?? [])].filter((e) => e.checkVisibility({ visibilityProperty: true })).map((e) => e.id.replace("quickaccess_tab_", "") + (e.getAttribute("aria-selected") === "true" ? "*" : "")); },
    shown() { return this.menu?.document.querySelector(".page.active")?.innerText ?? ""; },
    untouched() {                                                                       // the components and their lists are as they were made
      const box = document.getElementById("root"), stack = [box[Object.keys(box).find((k) => k.startsWith("__reactContainer"))].stateNode.current];
      while (stack.length) {
        const fiber = stack.pop(), list = fiber.memoizedProps?.tabs ?? fiber.memoizedProps?.entries;
        if (Array.isArray(list) && (list.some((t) => t.key === 998) || ![Bar, Contents].includes(fiber.type) && !how.has("other"))) return false;
        if (fiber.sibling) stack.push(fiber.sibling);
        if (fiber.child) stack.push(fiber.child);
      }
      return window.ltfaSidemenu === undefined || !("ltfaSidemenu" in window) ? true : how.toString() !== "";
    },
    decky() {                                                                           // somebody else's entry, added in the same way
      const box = document.getElementById("root"), stack = [box[Object.keys(box).find((k) => k.startsWith("__reactContainer"))].stateNode.current];
      while (stack.length) {
        const fiber = stack.pop(), props = fiber.memoizedProps;
        if (Array.isArray(props?.tabs) && !props.tabs.some((t) => t.key === 999)) {
          const entry = { key: 999, title: h("div", {}, "Decky"), tab: icon("M4 4v16h16"), decky: true, initialVisibility: true, panel: h("div", {}, "Plugins") };
          const real = fiber.type, ours = (p) => { if (!p.tabs.some((t) => t.key === 999)) p.tabs.push(entry); return real(p); };
          for (const one of [fiber, fiber.alternate]) if (one) one.type = ours;
        }
        if (fiber.sibling) stack.push(fiber.sibling);
        if (fiber.child) stack.push(fiber.child);
      }
    },
  };
})();
