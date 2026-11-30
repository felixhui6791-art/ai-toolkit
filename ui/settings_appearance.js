(() => {
  const root = document.documentElement;
  const key = "aiToolkit.settings.theme";
  const buttons = () => document.querySelectorAll(".theme-choice [data-set-theme]");

  function apply(theme) {
    root.dataset.theme = theme;
    for (const button of buttons()) {
      button.setAttribute("aria-pressed", String(button.dataset.setTheme === theme));
    }
    window.webkit?.messageHandlers?.aiToolkitDashboard?.postMessage({action: "appearance", theme});
  }

  let theme = "white";
  try { if (localStorage.getItem(key) === "gray") theme = "gray"; } catch {}
  apply(theme);

  function fit() {
    const scale = Math.max(0.8, Math.min(1, root.clientWidth / 860));
    root.style.setProperty("--settings-scale", scale);
  }
  fit();
  window.addEventListener("resize", fit);
  new ResizeObserver(fit).observe(root);

  document.addEventListener("DOMContentLoaded", () => {
    apply(root.dataset.theme);
    for (const button of buttons()) {
      button.addEventListener("click", () => {
        const selected = button.dataset.setTheme;
        try { localStorage.setItem(key, selected); } catch {}
        apply(selected);
      });
    }
  });
})();
