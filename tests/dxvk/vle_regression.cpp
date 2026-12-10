#include <array>
#include <cstdint>

#include "tests/test_common.h"
#include "util/util_vle.h"

namespace dxbc_spv::tests {
TestState g_testState;
namespace util {
void testVariableLengthEncodingBasic();
void testVariableLengthEncodingInvalid();

void testVariableLengthEncodingFullWidth() {
  using namespace dxbc_spv::util;
  std::array<uint8_t, 9u> data = { };

  for (uint64_t value : { 0x0080000000000000ull, 0x7fffffffffffffffull,
                         0x8000000000000000ull, 0xff80000000000000ull }) {
    ok(vle::encodedSize(value) == data.size());
    ok(vle::encode(value, data.data(), data.size()) == data.size());
    ok(data[0u] == 0xffu);

    uint64_t decoded = 0u;
    ok(vle::decode(decoded, data.data(), data.size()) == data.size());
    ok(decoded == value);
  }
}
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
