const toggle = document.querySelector('.nav-toggle');
const links = document.getElementById('nav-links');
const closeMenu = () => {
  links?.classList.remove('open');
  toggle?.setAttribute('aria-expanded', 'false');
};
toggle?.addEventListener('click', () => {
  const open = links.classList.toggle('open');
  toggle.setAttribute('aria-expanded', String(open));
});
// Collapse the mobile menu after following a link.
links?.querySelectorAll('a').forEach((a) =>
  a.addEventListener('click', closeMenu),
);
// Escape closes the menu and returns focus to the toggle.
document.addEventListener('keydown', (e) => {
  if (e.key === 'Escape' && links?.classList.contains('open')) {
    closeMenu();
    toggle?.focus();
  }
});
// Tapping outside the header closes the menu.
document.addEventListener('click', (e) => {
  if (!links?.classList.contains('open')) return;
  if (e.target.closest('.site-header')) return;
  closeMenu();
});
