#include "my_application.h"

int main(int argc, char** argv) {
  // WM_CLASS (X11) and the app id (Wayland) both become the application id,
  // so the desktop shell matches the window to dev.rpm.rpm_desktop.desktop
  // and shows its icon in the dock / taskbar.
  g_set_prgname(APPLICATION_ID);
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
