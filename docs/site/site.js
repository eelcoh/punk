if (window.hljs) {
  hljs.highlightBlock(document.querySelector(".specimen code"));
}

const copy = document.getElementById("copy-install");
const command = document.getElementById("install-command");
const status = document.getElementById("copy-status");

if (navigator.clipboard) {
  copy.hidden = false;
  copy.addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(command.textContent.trim());
      status.textContent = "Copied.";
    } catch {
      status.textContent = "Select the command to copy it.";
    }
  });
}
