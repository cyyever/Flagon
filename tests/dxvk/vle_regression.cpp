#include "tests/test_common.h"

namespace dxbc_spv::tests {
TestState g_testState;
namespace util {
void testVariableLengthEncodingBasic();
void testVariableLengthEncodingInvalid();
void testVariableLengthEncodingFullWidth();
}
}

int main() {
  using namespace dxbc_spv::tests;
  RUN_TEST(util::testVariableLengthEncodingBasic);
  RUN_TEST(util::testVariableLengthEncodingInvalid);
  RUN_TEST(util::testVariableLengthEncodingFullWidth);
  std::cout << "VLE checks: " << g_testState.testsRun
            << ", failures: " << g_testState.testsFailed << '\n';
  return g_testState.testsFailed ? 1 : 0;
}
