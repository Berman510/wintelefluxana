// What runs in Steam's interface: an entry of our own in the quick access menu ("..."). sidemenu.py puts it in and takes it out.
//
// It decides nothing. show() gets what the panel says, as data, and every text of it is set as text. Presses go back as the name of a
// button, through the function ltfaSidemenu that the debugging protocol makes in this page.
//
// HOW. Steam draws the menu with React. Two of its components, the bar of icons and the contents, get the same list of tabs. look() finds
// them by what they are given, never by their names, and puts a function around each that adds our tab to that list and then calls
// Steam's own. When the two are not there as expected it changes nothing and says why.
//
// AN ERROR HERE MUST NOT REACH STEAM'S MENU. What is done before Steam's function is called cannot throw; our panel stands in a boundary that draws
// a simpler one instead; and a tab that did not come to the screen the first time Steam drew it, or the first time it was the open one, is left
// out the next time.
//
// This file is one expression: the object that the service keeps.
(() => {
  "use strict";
  const KEY = 998;                            // of our tab. Steam's own are 0 to 8, Decky's is 999
  const OPEN_FIRST = 4;                       // Steam's quick settings: where the menu goes when our tab was open and is taken out
  const MOST = 200000;                        // parts of the page that are looked at
  const ANSWER = 5000;                        // milliseconds without an answer after which the panel says so
  const PLACE = Symbol.for("ltfa.sidemenu");

  let element = null;                         // what Steam's own elements are marked with
  let Focus = null;                           // Steam's component for what a controller can go to, or null
  let view = null;                            // what show() got last
  let silent = false;                         // the service did not answer
  let waits = 0;                              // the timer for that
  let removed = false;
  let broken = "";                            // why it was given up
  let chosen = false, menuVisible;            // what the contents were drawn with: our tab is the open one; bMenuVisible, undefined without it
  let shown = false;
  const parts = new Map();                    // Steam's function -> ours around it
  const steams = new Map();                   // and back
  const panels = new Set();                   // ours that are drawn
  const failures = { icon: 0, title: 0, open: 0 };          // how often Steam drew its part and ours was not there then; open: when ours was the open one
  const opening = new Map();                  // "icon" or "title" -> what was on the screen when it was drawn with ours open. Only until the end of that drawing
  let worked = false;                         // our page was on the screen once
  let shut = false;                           // Steam failed with ours as the open one: it is left out until another one is open
  let plain = false;                          // our page has buttons without Steam's component, because that failed in it
  const nodes = { icon: new Set(), title: new Set() };      // of our tab, in Steam's windows

  const tell = (message) => { try { window.ltfaSidemenu?.(JSON.stringify(message)); } catch { /* the service is gone */ } };
  const h = (type, { key = null, ...props }, ...children) =>
    ({ $$typeof: element, type, key, ref: null, props: children.length ? { ...props, children: children.length > 1 ? children : children[0] } : props });
  const text = (value) => String(value ?? "").slice(0, 400);

  // ---- what we draw

  const drawn = (part) => [...nodes[part]].filter((node) => node.isConnected);
  const keep = (part) => (node) => {
    if (node) {
      nodes[part].add(node);
      const entry = part === "icon" && node.closest("[role=tab]");
      if (entry) entry.style.display = "";            // a service before this one may have hidden it, see remove()
      node.ownerDocument.addEventListener("visibilitychange", check);
      return;
    }
    later(() => {
      for (const old of nodes[part]) if (!old.isConnected) nodes[part].delete(old);
      // Steam took the menu down, and may build another one that knows nothing of us.
      if (part === "icon" && !nodes.icon.size && !removed) tell({ do: "look" });
    });
  };
  const keepIcon = keep("icon"), keepTitle = keep("title");
  const later = (what) => { Promise.resolve().then(what).catch(() => {}); };      // when Steam has finished drawing

  function Component(props) { this.props = props; this.state = { failed: false }; }
  Component.prototype.isReactComponent = {};  // by this React knows a class, and gives it its updater
  class Guard extends Component {
    static getDerivedStateFromError() { opening.clear(); return { failed: true }; }       // ours, and not Steam's
    render() { return this.state.failed ? this.props.instead : this.props.children; }
  }
  class Panel extends Component {
    componentDidMount() {
      panels.add(this);
      worked = true;
      failures.open = 0;
      if (plain !== Boolean(this.props.plain)) { plain = !plain; tell({ do: "look" }); }
      later(check);
    }
    componentWillUnmount() { panels.delete(this); later(check); }
    redraw() { this.updater.enqueueForceUpdate(this); }
    render() { return draw(this.props.plain ? null : Focus); }
  }

  const CSS = `
.ltfa{padding:0 16px 24px;font-size:14px;line-height:18px;color:#dcdedf;overflow-wrap:anywhere}
.ltfa-head{color:#fff;font-size:16px;line-height:22px;margin-bottom:8px}
.ltfa-values{display:grid;grid-template-columns:1fr 1fr;gap:4px;margin-bottom:8px}
.ltfa-value{background:#ffffff14;border-radius:2px;padding:6px 10px}
.ltfa-value b{display:block;color:#fff;font-size:20px;line-height:24px;font-weight:600}
.ltfa-value span,.ltfa-soft{color:#b8bcbf;font-size:12px;line-height:16px}
.ltfa-line{display:flex;gap:8px;margin:4px 0}
.ltfa-line i{flex:none;width:10px;height:10px;border-radius:50%;margin-top:4px;background:#8c8c8c}
.ltfa-line i.healthy{background:#2ea043}.ltfa-line i.degraded{background:#f0a020}.ltfa-line i.stale,.ltfa-line i.unavailable{background:#e5484d}
.ltfa-note{background:#3ba0ff33;border-left:3px solid #3ba0ff;padding:6px 10px;margin:8px 0;white-space:pre-line}
.ltfa-note.bad{background:#e5484d33;border-color:#e5484d}
.ltfa-about{margin:4px 0 4px 20px}
.ltfa-buttons{margin:8px 0}
.ltfa-button{display:block;box-sizing:border-box;width:100%;min-height:40px;margin:4px 0;padding:10px 12px;border:0;border-radius:2px;background:#3d4450;color:#fff;
font:inherit;line-height:20px;text-align:left;cursor:pointer}
.ltfa-button.in{width:calc(100% - 20px);margin-left:20px;background:#2a303a}
.ltfa-button.off{color:#8b929a;background:#23272f;cursor:default}
.ltfa-button.ltfa-focus,.ltfa-button.gpfocus,.ltfa-button:focus-visible{background:#fff;color:#0e141b;outline:0}
.ltfa-button.off.ltfa-focus,.ltfa-button.off.gpfocus,.ltfa-button.off:focus-visible{background:#b8bcbf}`;

  function draw(Focusable) {
    const v = view ?? { buttons: [], values: [], lines: [], notes: [{ text: "One moment..." }] };
    const notes = silent ? [{ text: "LTFA's side menu service does not answer. Recording goes on without it.", bad: true }] : v.notes;
    const button = (b) => {
      if (!b.id) return h("div", { key: b.place, className: "ltfa-about ltfa-soft" }, text(b.text));
      const press = (event) => { if (!b.off) { expectAnswer(); tell({ do: "press", id: b.id, by: text(event?.type).slice(0, 20) }); } return true; };
      const looks = { key: b.place, role: "button", "aria-disabled": Boolean(b.off), className: `ltfa-button${b.in ? " in" : ""}${b.off ? " off" : ""}` };
      // One that is off keeps the focus, or a controller would lose its place.
      return Focusable ? h(Focusable, { ...looks, focusable: true, focusClassName: "ltfa-focus", onActivate: press }, text(b.text))
        : h("button", { ...looks, type: "button", onClick: press }, text(b.text));
    };
    // B closes the menu, as everywhere in Steam, but when something of ours is unfolded it folds that.
    const back = v.back ? (event) => { event?.stopPropagation?.(); tell({ do: "press", id: "back", by: text(event?.type).slice(0, 20) }); return true; } : undefined;
    const list = { key: "buttons", className: "ltfa-buttons" }, buttons = v.buttons.map(button);
    return h("div", { className: "ltfa" }, [
      h("style", { key: "style" }, CSS),
      v.head ? h("div", { key: "head", className: "ltfa-head" }, text(v.head)) : null,
      h("div", { key: "values", className: "ltfa-values" }, v.values.map(([name, value], n) =>
        h("div", { key: String(n), className: "ltfa-value" }, h("b", {}, text(value)), h("span", {}, text(name))))),
      ...v.lines.map((line, n) => h("div", { key: `line${n}`, className: "ltfa-line" }, h("i", { className: text(line.dot) }), h("span", {}, text(line.text)))),
      ...notes.map((note, n) => h("div", { key: `note${n}`, className: `ltfa-note${note.bad ? " bad" : ""}` }, text(note.text))),
      Focusable ? h(Focusable, { ...list, "flow-children": "column", ...(back ? { onCancel: back } : {}) }, buttons) : h("div", list, buttons),
      v.foot ? h("div", { key: "foot", className: "ltfa-soft" }, text(v.foot)) : null,
    ]);
  }

  let tab = null;
  function makeTab(tabs) {
    // A copy of one of Steam's, so that what we do not know of is in it too. Not of one that can be forbidden.
    const like = tabs.find((t) => Number.isInteger(t.key) && t.eFeature === undefined && t.allowInKioskMode === undefined) ?? tabs[0];
    const svg = h("svg", { viewBox: "0 0 24 24", width: 24, height: 24, fill: "none", stroke: "currentColor", strokeWidth: 2, strokeLinecap: "round",
      strokeLinejoin: "round" }, h("path", { d: "M2 13h4l3-8 5 15 3-9 1 2h4" }));
    const last = h("div", { style: { padding: "16px" } }, "LTFA could not draw this page. Recording goes on without it.");
    return { ...like, eFeature: undefined, allowInKioskMode: undefined, key: KEY, strTitle: "LTFA",
      tab: h("span", { ref: keepIcon, style: { display: "flex" } }, svg),
      title: h("div", { ref: keepTitle, style: { padding: "12px 16px 4px", fontSize: "20px", fontWeight: "600", color: "#fff" } }, "LTFA"),
      panel: h(Guard, { instead: h(Guard, { instead: last }, h(Panel, { plain: true })) }, h(Panel, {})) };
  }

  // ---- around Steam's two components

  const isTab = (t) => t !== null && typeof t === "object" && ["key", "title", "tab", "panel"].every((name) => name in t);
  const isMenu = (p) => Array.isArray(p?.tabs) && "activeTab" in p && p.tabs.every(isTab) && p.tabs.filter((t) => Number.isInteger(t.key) && t.key < 100).length >= 3;
  const store = () => { try { return window.SteamUIStore.WindowStore.GamepadUIMainWindowInstance.MenuStore; } catch { return undefined; } };
  const steamsChoice = () => { const s = store(); return s?.GetQuickAccessTab?.() ?? s?.m_eQuickAccessTab; };
  const isOpen = (props) => steamsChoice() === KEY || props.activeTab === KEY;

  function withOurs(props) {
    tab ??= makeTab(props.tabs);
    let tabs = props.tabs;
    if (!tabs.some((t) => t.key === KEY)) {
      // Into Steam's own list: it opens only tabs that are in it. A list that cannot be changed is copied.
      if (Object.isExtensible(tabs)) tabs.push(tab); else tabs = [...tabs, tab];
    }
    // When Steam has made its list anew, ours was not in it a moment ago, and another tab was taken for the open one.
    const activeTab = steamsChoice() === KEY ? KEY : props.activeTab;
    return tabs === props.tabs && activeTab === props.activeTab ? props : { ...props, tabs, activeTab };
  }

  function withoutOurs(props) {
    takeOut(props.tabs);
    return isOpen(props) ? { ...props, activeTab: (props.tabs.find((t) => t.key === OPEN_FIRST) ?? props.tabs[0]).key } : props;
  }
  /** Drawn with ours open for the first time: when React draws that again at once, with nothing new on the screen, Steam failed in it. */
  function failsOpen(part) {
    if (opening.get(part) === top()) return true;
    opening.set(part, top());
    later(() => opening.clear());
    return false;
  }
  function shutOurs() {
    shut = true;
    failures.open += 1;
    later(() => {
      shut = false;
      if (failures.open >= 3) broken = "Steam did not draw the open entry";
      if (steamsChoice() === KEY) store()?.SetQuickAccessTab?.(OPEN_FIRST);
      tell({ do: "look" });
    });
  }

  function around(steam, part) {
    let tried = false;
    const ours = function (props, second) {
      // Without them: React calls a component so to describe an error.
      if (!isMenu(props)) return steam(props, second);
      let given = props;
      try {
        if (!removed && !broken) {
          const there = drawn(part).length > 0;
          if (there) { tried = false; failures[part] = 0; }
          if (!worked && !shut && isOpen(props) && failsOpen(part)) shutOurs();
          if (shut) {
            tried = false;
            given = withoutOurs(props);
          } else if (tried) {                 // drawn once, and it did not come to the screen: most likely Steam cannot draw it
            tried = false;
            takeOut(props.tabs);
            if ((failures[part] += 1) >= 3) broken = "Steam did not draw the entry";
          } else {
            given = withOurs(props);
            tried = !there;
          }
          if (part === "title") {
            chosen = given.activeTab === KEY;
            menuVisible = given.bMenuVisible;
            later(check);
          }
        }
      } catch (error) {
        given = props;
        broken = text(error);
      }
      return steam(given, second);
    };
    parts.set(steam, ours);
    steams.set(ours, steam);
    return ours;
  }

  // ---- whether somebody sees it

  /** Ours is the open tab, and the menu is open. Steam says so itself; if that has another name one day, the menu's window does. */
  function isShown() {
    if (!chosen || !panels.size || menuVisible === false) return false;
    const pages = drawn("title").map((node) => node.ownerDocument);
    return menuVisible === undefined ? pages.some((page) => page.visibilityState === "visible")
      : !pages.every((page) => page.visibilityState === "hidden" && (page.defaultView?.innerWidth ?? 0) <= 1);
  }
  function check() {
    const now = isShown() && !removed;
    if (now === shown) return;
    shown = now;
    if (now) { view = null; expectAnswer(); redraw(); } else { clearTimeout(waits); waits = 0; }
    tell({ do: now ? "open" : "close" });
  }
  function expectAnswer() {
    if (!waits) waits = setTimeout(() => { waits = 0; silent = true; redraw(); }, ANSWER);
  }
  function redraw() { for (const panel of panels) panel.redraw(); }

  // ---- finding Steam's components

  function* walk(top) {
    const stack = [top];
    for (let n = 0; stack.length && n < MOST; n += 1) {
      const fiber = stack.pop();
      yield fiber;
      if (fiber.sibling && fiber !== top) stack.push(fiber.sibling);
      if (fiber.child) stack.push(fiber.child);
    }
  }
  function top() {
    const box = document.getElementById("root"), name = box && Object.keys(box).find((k) => k.startsWith("__reactContainer$"));
    return name ? box[name].stateNode?.current ?? box[name] : null;
  }
  const isFunction = (fiber) => (fiber.tag === 0 || fiber.tag === 15) && typeof fiber.type === "function";
  function menus() {
    const root = top();
    return root ? [...walk(root)].filter((fiber) => isFunction(fiber) && isMenu(fiber.memoizedProps)) : [];
  }
  function roleBelow(fiber, role) {
    for (const one of walk(fiber)) if (one !== fiber && one.memoizedProps?.role === role && typeof one.elementType !== "string") return one;
    return null;
  }
  const both = (fiber) => [fiber, fiber.alternate].filter(Boolean);
  function takeOut(tabs) { const at = tabs.findIndex((t) => t?.key === KEY); if (at >= 0 && Object.isExtensible(tabs)) tabs.splice(at, 1); }

  /** Put the entry in where it is missing. state: 'in'; 'none', there is no such menu now; 'unfit', there is one and it is not as expected;
      'deaf', it is in, and the service would not hear of a press. controller: whether that reaches our buttons. */
  function look() {
    const gameMode = Boolean(store()) || Boolean(window.SteamUIStore?.WindowStore?.GamepadUIMainWindowInstance);
    const answer = (state, why = "") => ({ state, why, game_mode: gameMode, controller: Focus !== null && !plain, drawn: drawn("icon").length > 0, shown });
    if (removed || broken) return answer("unfit", broken || "it was taken out");
    const found = menus();
    if (!found.length) return answer("none", top() ? "no list of tabs" : "no interface");
    const mark = found[0].memoizedProps.tabs.find((t) => t.tab?.$$typeof)?.tab.$$typeof;
    if (String(mark) !== "Symbol(react.transitional.element)") return answer("unfit", "elements of another kind");
    const bars = found.filter((fiber) => roleBelow(fiber, "tablist")), others = found.filter((fiber) => !bars.includes(fiber));
    if (!bars.length || !others.length) return answer("unfit", bars.length ? "no contents" : "no bar of icons");
    element = mark;
    // What Steam's own icons are made of: it takes the focus of a controller, and its A button as onActivate.
    const entry = roleBelow(bars[0], "tab");
    Focus = entry && "onActivate" in entry.memoizedProps && "focusable" in entry.memoizedProps ? entry.elementType : null;
    for (const fiber of found) {
      const steam = steams.get(fiber.type) ?? fiber.type;
      const ours = parts.get(steam) ?? around(steam, bars.includes(fiber) ? "icon" : "title");
      for (const one of both(fiber)) if (one.type === steam) one.type = ours;
    }
    if (failures.icon || failures.title || failures.open) return answer("unfit", "Steam did not draw the entry");
    return typeof window.ltfaSidemenu === "function" ? answer("in") : answer("deaf", "the page cannot call LTFA");
  }

  function remove() {
    if (removed) return true;
    removed = true;
    clearTimeout(waits);
    window.removeEventListener("pagehide", leaving);
    if (window[PLACE] === keeper) delete window[PLACE];
    delete window.ltfaSidemenu;
    for (const fiber of menus()) {
      takeOut(fiber.memoizedProps.tabs);
      for (const one of both(fiber)) if (steams.has(one.type)) one.type = steams.get(one.type);
    }
    // Steam draws the menu again only when something in it changes. Until then what is there is hidden.
    for (const node of [...nodes.icon, ...nodes.title]) node.ownerDocument.removeEventListener("visibilitychange", check);
    for (const node of drawn("icon")) { const entry = node.closest("[role=tab]"); if (entry) entry.style.display = "none"; }
    if (steamsChoice() === KEY) store()?.SetQuickAccessTab?.(OPEN_FIRST);
    return true;
  }
  const leaving = () => tell({ do: "look" });

  const keeper = {
    look, remove,
    /** What the panel says from now on. Returns whether somebody sees it. */
    show(next) { clearTimeout(waits); waits = 0; silent = false; view = next; redraw(); check(); return shown; },
  };
  window[PLACE]?.remove();                    // of a service that ended without a goodbye
  window[PLACE] = keeper;
  window.addEventListener("pagehide", leaving);
  return keeper;
})()
