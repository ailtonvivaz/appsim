"use strict";

const one = selector => document.querySelector(selector);
const all = selector => [...document.querySelectorAll(selector)];
const icon = name => '<svg class="icon" aria-hidden="true"><use href="#' + name + '"/></svg>';

// Scroll only the guide list. An in-page link still owns the article position.
function revealGuide(menu) {
  const current = menu.querySelector("[aria-current]");
  if (!current?.offsetHeight || !menu.clientHeight) return;
  const item = current.getBoundingClientRect();
  const bounds = menu.getBoundingClientRect();
  if (item.top < bounds.top || item.bottom > bounds.bottom) {
    menu.scrollTop += item.top - bounds.top - menu.clientHeight / 2;
  }
}

const guides = one("#guides");
if (guides) {
  const compact = matchMedia("(max-width: 850px)");
  function arrangeGuides() {
    for (const group of guides.querySelectorAll("details")) {
      group.open = !compact.matches || !!group.querySelector("[aria-current]");
    }
    revealGuide(guides);
  }
  compact.addEventListener("change", arrangeGuides);
  arrangeGuides();
}

function disclosure(button) {
  const target = document.getElementById(button.getAttribute("aria-controls"));
  function set(open) {
    target.classList.toggle("open", open);
    button.setAttribute("aria-expanded", String(open));
    if (open && target === guides) revealGuide(target);
    if (button.id === "toggle") button.querySelector("use").setAttribute("href", open ? "#close" : "#menu");
  }
  button.addEventListener("click", () => set(!target.classList.contains("open")));
  document.addEventListener("click", event => {
    if (!target.classList.contains("open")) return;
    const path = event.composedPath();
    if (!path.includes(button) && !path.includes(target)) set(false);
  });
  document.addEventListener("keydown", event => {
    if (event.key === "Escape" && target.classList.contains("open")) {
      set(false);
      button.focus();
    }
  });
}
all("button[aria-expanded]").forEach(disclosure);

let noticeTimer;
function feedback(text) {
  const message = one("#feedback");
  message.textContent = text;
  clearTimeout(noticeTimer);
  noticeTimer = setTimeout(() => { message.textContent = ""; }, 2300);
}

async function copy(text) {
  try {
    await navigator.clipboard.writeText(text);
    return true;
  } catch {
    const input = document.createElement("textarea");
    input.style.position = "fixed";
    input.style.top = "-500px";
    input.value = text;
    const previous = document.activeElement;
    document.body.append(input);
    input.select();
    try {
      return document.execCommand("copy");
    } catch {
      return false;
    } finally {
      input.remove();
      previous?.focus({ preventScroll: true });
    }
  }
}

all("pre code, .command code").forEach(code => {
  let holder = code.parentElement;
  if (holder.tagName === "PRE") {
    const wrapper = document.createElement("div");
    wrapper.className = "snippet";
    holder.replaceWith(wrapper);
    wrapper.append(holder);
    holder = wrapper;
  }
  const button = document.createElement("button");
  button.className = "copy";
  button.setAttribute("aria-label", "Copy code");
  button.title = "Copy code";
  button.innerHTML = icon("copy");
  holder.append(button);
  button.addEventListener("click", async () => {
    if (await copy(code.textContent)) {
      feedback("Copied to clipboard");
      button.innerHTML = icon("check");
      setTimeout(() => { button.innerHTML = icon("copy"); }, 1500);
    } else {
      const selection = window.getSelection();
      selection.selectAllChildren(code);
      feedback("Code selected. Press ⌘C or Ctrl+C to copy.");
    }
  });
});

const save = one("#save");
if (save) {
  save.addEventListener("click", () => {
    const saved = one(".device").classList.toggle("saved");
    save.setAttribute("aria-pressed", String(saved));
    save.title = saved ? "Remove saved hike" : "Save hike";
  });
  const map = one(".map");
  const motion = matchMedia("(prefers-reduced-motion: reduce)");
  let pending = false;
  addEventListener("scroll", () => {
    if (pending || motion.matches || scrollY > innerHeight * 1.5) return;
    pending = true;
    requestAnimationFrame(() => {
      map.style.setProperty("--parallax", Math.min(50, scrollY * 0.07) + "px");
      pending = false;
    });
  }, { passive: true });
}

const tabs = all('[role="tab"]');
function activate(tab) {
  for (const item of tabs) {
    const selected = item === tab;
    item.setAttribute("aria-selected", String(selected));
    item.tabIndex = selected ? 0 : -1;
    const panel = document.getElementById(item.getAttribute("aria-controls"));
    panel.hidden = !selected;
    panel.tabIndex = selected ? 0 : -1;
  }
}
if (tabs.length) activate(tabs[0]);
tabs.forEach((tab, idx) => {
  tab.addEventListener("click", () => activate(tab));
  tab.addEventListener("keydown", event => {
    const actions = { ArrowLeft: idx - 1, ArrowRight: idx + 1, Home: 0, End: tabs.length - 1 };
    if (!Object.hasOwn(actions, event.key)) return;
    event.preventDefault();
    const next = tabs[(actions[event.key] + tabs.length) % tabs.length];
    activate(next);
    next.focus();
  });
});

const sidebar = one("aside");
if (sidebar) {
  const links = all("aside a");
  const sections = links.map(link => document.getElementById(link.hash.slice(1)));
  let current;
  function highlight() {
    const top = one(".top").offsetHeight + 44;
    let idx = sections.findLastIndex(heading => heading.getBoundingClientRect().top <= top);
    if (scrollY + innerHeight >= document.documentElement.scrollHeight - 2) idx = links.length - 1;
    if (idx === current) return;
    links[current]?.removeAttribute("aria-current");
    current = idx;
    if (idx < 0) return;
    const active = links[idx];
    active.setAttribute("aria-current", "location");
    const y = active.offsetTop - sidebar.scrollTop;
    if (y < 0 || y + active.offsetHeight > sidebar.clientHeight) {
      sidebar.scrollTop = active.offsetTop - sidebar.clientHeight / 2;
    }
  }
  addEventListener("scroll", highlight, { passive: true });
  addEventListener("resize", highlight);
  highlight();
}

const dialog = one("#search");
const query = one("#query");
const results = one("#results");
const docs = window.appsimDocs.map(([page, title, url, text]) => ({
  page, title, url, terms: text.toLowerCase(), heading: (page + " " + title).toLowerCase()
}));

function search() {
  const words = query.value.trim().toLowerCase().split(/\s+/).filter(Boolean);
  const matches = [];
  for (const doc of docs) {
    let score = 0;
    for (const word of words) {
      if (doc.heading.includes(word)) score += 8;
      else if (doc.terms.includes(word)) score++;
      else { score = -1; break; }
    }
    if (score >= 0 && (words.length || !doc.url.includes("#"))) matches.push({ doc, score });
  }
  matches.sort((a, b) => b.score - a.score);
  results.replaceChildren();
  one("#message").textContent = !words.length ? "Browse guides and examples" :
    matches.length ? matches.length + (matches.length === 1 ? " result" : " results") :
    "No matches. Try “touch”, “SwiftUI” or “offline”.";
  for (const { doc } of matches) {
    const item = document.createElement("li");
    const link = document.createElement("a");
    const group = document.createElement("small");
    link.href = doc.url;
    group.textContent = doc.page;
    link.append(group, doc.title);
    link.addEventListener("click", () => dialog.close());
    item.append(link);
    results.append(item);
  }
  results.scrollTop = 0;
}

function openSearch() {
  query.value = "";
  search();
  dialog.showModal();
  query.focus();
}
one("#find").addEventListener("click", openSearch);
one("#dismiss").addEventListener("click", () => dialog.close());
dialog.addEventListener("click", event => {
  if (event.target === dialog) {
    const rect = dialog.getBoundingClientRect();
    if (event.clientX < rect.left || event.clientX > rect.right ||
        event.clientY < rect.top || event.clientY > rect.bottom) dialog.close();
  }
});
query.addEventListener("input", search);
document.addEventListener("keydown", event => {
  if (dialog.open) {
    if (event.key === "Enter" && event.target === query) {
      event.preventDefault();
      results.querySelector("a")?.click();
    }
    if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      event.preventDefault();
      const items = [query, ...results.querySelectorAll("a")];
      const next = items.indexOf(event.target) + (event.key === "ArrowDown" ? 1 : -1);
      items[(next + items.length) % items.length].focus();
    }
    return;
  }
  if ((event.key.toLowerCase() === "k" && (event.metaKey || event.ctrlKey)) ||
      (event.key === "/" && !event.altKey && !event.metaKey && !event.ctrlKey)) {
    event.preventDefault();
    openSearch();
  }
});
document.documentElement.classList.add("ready");
