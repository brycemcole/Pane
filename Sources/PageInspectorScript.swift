import WebKit

enum PageInspectorScript {
    static let world = WKContentWorld.world(name: "PanePageInspector")

    static let source = #"""
    (() => {
        if (globalThis.paneInspector || !/^https?:$/.test(location.protocol)) return;

        const host = location.hostname.toLowerCase().replace(/^\[|\]$/g, "");
        const rules = new CSSStyleSheet();
        const preview = new CSSStyleSheet();
        const picker = new CSSStyleSheet();
        const frameShield = "iframe, frame, embed, object { pointer-events: none !important; }";
        let token = null;
        let press = null;
        let selected = null;
        let ancestors = [];
        let selector = null;
        let highlighting = false;
        let outline = null;
        let scheduled = false;

        function attachSheets() {
            const sheets = document.adoptedStyleSheets;
            const missing = [rules, preview, picker].filter(sheet => !sheets.includes(sheet));
            if (missing.length) document.adoptedStyleSheets = [...sheets, ...missing];
        }

        function addRule(sheet, selector) {
            try {
                sheet.insertRule(selector + " { display: none !important; }", sheet.cssRules.length);
                return true;
            } catch {
                return false;
            }
        }

        function matchCount(selector) {
            try { return document.querySelectorAll(selector).length; }
            catch { return 0; }
        }

        function durable(value) {
            return value && value.length <= 120 && !/\d{4}|[a-f0-9]{8,}/i.test(value);
        }

        function anchor(element, uniqueOnly) {
            const tag = CSS.escape(element.localName);
            if (durable(element.id)) {
                const id = tag + "#" + CSS.escape(element.id);
                if (matchCount(id) === 1) return id;
            }
            for (const name of ["data-ad-slot", "data-slot", "data-testid", "data-test", "aria-label"]) {
                const value = element.getAttribute(name);
                if (!durable(value)) continue;
                const candidate = tag + "[" + name + '="' + CSS.escape(value) + '"]';
                if (!uniqueOnly || matchCount(candidate) === 1) return candidate;
            }
            const classes = [...element.classList].filter(durable).slice(0, 8);
            const adClass = classes.find(value => /(^|[-_])(ads?|advert\w*|sponsor\w*)([-_]|$)/i.test(value));
            const named = classes.filter(value => value.length > 2);
            const candidate = tag + named.map(value => "." + CSS.escape(value)).join("");
            if (adClass) {
                const adSelector = tag + "." + CSS.escape(adClass);
                if (!uniqueOnly || matchCount(adSelector) === 1) return adSelector;
            }
            if (named.length && matchCount(candidate) === 1) return candidate;
            return null;
        }

        function selectorFor(element) {
            const direct = anchor(element, false);
            if (direct) return direct;
            const path = [];
            let node = element;
            while (node && node !== document.body && node !== document.documentElement) {
                const stable = node === element ? null : anchor(node, true);
                if (stable) return [stable, ...path].join(" > ");
                let index = 1;
                for (let sibling = node.previousElementSibling; sibling; sibling = sibling.previousElementSibling) {
                    if (sibling.localName === node.localName) index++;
                }
                path.unshift(CSS.escape(node.localName) + ":nth-of-type(" + index + ")");
                node = node.parentElement;
            }
            return [node === document.body ? "html > body" : "html", ...path].join(" > ");
        }

        function selectable(element) {
            return element && element !== document.body && element !== document.documentElement && element !== outline;
        }

        function updateOutline() {
            scheduled = false;
            if (!outline) return;
            if (!highlighting || !selected?.isConnected) {
                outline.style.display = "none";
                return;
            }
            const rect = selected.getBoundingClientRect();
            Object.assign(outline.style, {
                display: rect.width && rect.height ? "block" : "none",
                left: rect.left + "px", top: rect.top + "px",
                width: rect.width + "px", height: rect.height + "px",
            });
        }

        function scheduleOutline() {
            if (scheduled || !highlighting) return;
            scheduled = true;
            requestAnimationFrame(updateOutline);
        }

        const resize = new ResizeObserver(scheduleOutline);

        function select(element) {
            resize.disconnect();
            preview.replaceSync("");
            selected = selectable(element) ? element : null;
            highlighting = !!selected;
            selector = selected ? selectorFor(selected) : null;
            if (selected) resize.observe(selected);
            updateOutline();
            webkit.messageHandlers.paneInspector.postMessage({
                token,
                element: selected ? {
                    tag: "<" + selected.localName + ">",
                    selector,
                    matches: matchCount(selector),
                    canSelectParent: selectable(selected.parentElement),
                    canSelectChild: !!ancestors.length,
                } : null,
            });
        }

        function beginPick(event) {
            if (!token || !event.isTrusted || !event.isPrimary || event.button !== 0) return;
            press = { id: event.pointerId, x: event.clientX, y: event.clientY };
            event.stopImmediatePropagation();
        }

        function pick(event) {
            if (!token || !event.isTrusted || press?.id !== event.pointerId) return;
            const distance = Math.hypot(event.clientX - press.x, event.clientY - press.y);
            press = null;
            if (distance > 10) return;
            suppress(event);
            if (preview.cssRules.length) return;
            picker.replaceSync("");
            const element = document.elementFromPoint(event.clientX, event.clientY);
            picker.replaceSync(frameShield);
            if (!selectable(element)) return;
            ancestors = [];
            select(element);
        }

        function cancelPick(event) {
            if (press?.id === event.pointerId) press = null;
        }

        function suppress(event) {
            if (!token || !event.isTrusted) return;
            event.preventDefault();
            event.stopImmediatePropagation();
        }

        function isCurrent(input) {
            return token && token === input.token;
        }

        function matchesSelection(input) {
            return isCurrent(input) && !!selector && selector === input.selector;
        }

        let listenersAttached = false;
        const passiveTouchOptions = { capture: true, passive: false };

        function attachListeners() {
            if (listenersAttached) return;
            listenersAttached = true;
            window.addEventListener("pointerdown", beginPick, true);
            window.addEventListener("pointerup", pick, true);
            window.addEventListener("pointercancel", cancelPick, true);
            window.addEventListener("touchstart", suppress, passiveTouchOptions);
            window.addEventListener("touchend", suppress, passiveTouchOptions);
            window.addEventListener("click", suppress, true);
            window.addEventListener("contextmenu", suppress, true);
            window.addEventListener("scroll", scheduleOutline, true);
            window.addEventListener("resize", scheduleOutline);
            window.visualViewport?.addEventListener("resize", scheduleOutline);
            window.visualViewport?.addEventListener("scroll", scheduleOutline);
        }

        function detachListeners() {
            if (!listenersAttached) return;
            listenersAttached = false;
            window.removeEventListener("pointerdown", beginPick, true);
            window.removeEventListener("pointerup", pick, true);
            window.removeEventListener("pointercancel", cancelPick, true);
            window.removeEventListener("touchstart", suppress, passiveTouchOptions);
            window.removeEventListener("touchend", suppress, passiveTouchOptions);
            window.removeEventListener("click", suppress, true);
            window.removeEventListener("contextmenu", suppress, true);
            window.removeEventListener("scroll", scheduleOutline, true);
            window.removeEventListener("resize", scheduleOutline);
            window.visualViewport?.removeEventListener("resize", scheduleOutline);
            window.visualViewport?.removeEventListener("scroll", scheduleOutline);
        }

        globalThis.paneInspector = {
            start(input) {
                if (host !== input.host || !document.documentElement) return false;
                if (token) this.stop({ token });
                attachSheets();
                attachListeners();
                token = input.token;
                picker.replaceSync(frameShield);
                outline = document.createElement("div");
                outline.setAttribute("aria-hidden", "true");
                Object.assign(outline.style, {
                    all: "initial", position: "fixed", display: "none", pointerEvents: "none",
                    zIndex: "2147483647", boxSizing: "border-box", border: "2px solid #4a9fff",
                    borderRadius: "3px", background: "rgba(74, 159, 255, 0.17)",
                });
                document.documentElement.append(outline);
                return true;
            },
            stop(input) {
                if (!isCurrent(input)) return false;
                token = selected = selector = press = null;
                ancestors = [];
                highlighting = false;
                detachListeners();
                resize.disconnect();
                outline?.remove();
                outline = null;
                preview.replaceSync("");
                picker.replaceSync("");
                return true;
            },
            step(input) {
                if (!isCurrent(input) || !selected?.isConnected || preview.cssRules.length) return false;
                if (input.parent) {
                    if (!selectable(selected.parentElement)) return false;
                    ancestors.push(selected);
                    select(selected.parentElement);
                } else {
                    const child = ancestors.pop();
                    if (child?.parentElement !== selected) {
                        ancestors = [];
                        select(selected);
                        return false;
                    }
                    select(child);
                }
                return true;
            },
            preview(input) {
                if (!matchesSelection(input)) return false;
                preview.replaceSync("");
                if (input.enabled && !addRule(preview, selector)) return false;
                highlighting = !input.enabled;
                updateOutline();
                return true;
            },
            confirm(input) {
                return !!matchesSelection(input);
            },
            clear(input) {
                if (!isCurrent(input) || selector !== input.selector) return false;
                ancestors = [];
                select(null);
                return true;
            },
            apply(input) {
                if (host !== input.host) return false;
                rules.replaceSync("");
                for (const selector of input.selectors) addRule(rules, selector);
                if (input.selectors.length) attachSheets();
                return true;
            },
        };
    })();
    """#
}
