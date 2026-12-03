#include "log_capture.h"
#include "my_application.h"

int main(int argc, char** argv) {
  log_capture_start();
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
