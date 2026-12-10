// Host ASan+UBSan+LSan regression tests for dxbc-spirv static-analysis fixes:
// 1. Type::resolveFlattenedType(0) on empty Type (previously % 0 SIGFPE)
// 2. ScalarizePass::runPass on bvec2 ePhi with subDwordVectors=true (previously / 0 SIGFPE)
// 3. PropagateResourceTypesPass::runPartialVectorLoadRewritePass with OpFlag::eSparseFeedback
//    (previously use-after-move produced ScalarType::eVoid result type)

#include <cstdio>
#include <cstdlib>

#include "ir/ir.h"
#include "ir/ir_builder.h"
#include "ir/passes/ir_pass_propagate_resource_types.h"
#include "ir/passes/ir_pass_scalarize.h"

using namespace dxbc_spv::ir;

static int fail(const char *msg) {
  std::fprintf(stderr, "FAIL: %s\n", msg);
  return 1;
}

static int test_empty_type_resolve() {
  Type empty;
  if (empty.resolveFlattenedType(0u) != ScalarType::eVoid)
    return fail("empty Type::resolveFlattenedType(0) did not return eVoid");
  return 0;
}

static int test_scalarize_bool_vector_phi() {
  Builder builder;
  auto fn = builder.add(Op::Function(ScalarType::eVoid));
  auto ep = builder.add(Op::EntryPoint(fn, ShaderStage::eCompute));
  (void)ep;

  auto entry = builder.add(Op::Label());
  auto then_blk = builder.add(Op::Label());
  auto else_blk = builder.add(Op::Label());
  auto merge_blk = builder.add(Op::Label());

  builder.setCursor(entry);
  auto cond = builder.makeConstant(true);
  builder.add(Op::BranchConditional(cond, then_blk, else_blk));

  builder.setCursor(then_blk);
  auto t_val = builder.makeConstant(true, false);
  builder.add(Op::Branch(merge_blk));

  builder.setCursor(else_blk);
  auto f_val = builder.makeConstant(false, true);
  builder.add(Op::Branch(merge_blk));

  builder.setCursor(merge_blk);
  Op phi_op(OpCode::ePhi, BasicType(ScalarType::eBool, 2u));
  phi_op.addPhi(then_blk, t_val);
  phi_op.addPhi(else_blk, f_val);
  auto phi_def = builder.add(std::move(phi_op));
  (void)phi_def;
  builder.add(Op::Return());
  builder.add(Op::FunctionEnd());

  ScalarizePass::Options opts{};
  opts.subDwordVectors = true;
  ScalarizePass::runPass(builder, opts);
  return 0;
}

static int test_sparse_feedback_partial_vector_load() {
  Builder builder;
  auto fn = builder.add(Op::Function(ScalarType::eVoid));
  auto ep = builder.add(Op::EntryPoint(fn, ShaderStage::eCompute));

  // Structured buffer whose element is vec4<f32> (array[0] of vec4<f32>)
  Type buf_type = Type(BasicType(ScalarType::eF32, 4u)).addArrayDimension(0u);
  auto srv = builder.add(Op::DclSrv(buf_type, ep, 0u, 0u, 1u, ResourceKind::eBufferStructured));

  builder.add(Op::Label());
  auto desc = builder.add(Op::DescriptorLoad(ScalarType::eSrv, srv, builder.makeConstant(0u)));

  // Partial vector load of 2 components starting at component 1, with OpFlag::eSparseFeedback
  Type feedback_type = Type()
    .addStructMember(ScalarType::eU32)
    .addStructMember(BasicType(ScalarType::eF32, 2u));
  auto addr = builder.makeConstant(0u, 1u);
  Op load = Op::BufferLoad(feedback_type, desc, addr, 4u).setFlags(OpFlag::eSparseFeedback);
  auto load_def = builder.add(std::move(load));

  // Keep the load live
  auto status = builder.add(Op::CompositeExtract(ScalarType::eU32, load_def, builder.makeConstant(0u)));
  (void)status;
  builder.add(Op::Return());
  builder.add(Op::FunctionEnd());

  PropagateResourceTypesPass::runPartialVectorLoadRewritePass(builder);

  const auto& rewritten = builder.getOp(load_def);
  if (rewritten.getType() != feedback_type)
    return fail("sparse-feedback partial vector load rewrite corrupted result type (expected {u32, vec2<f32>})");
  return 0;
}

int main() {
  if (test_empty_type_resolve() != 0)
    return 1;
  if (test_scalarize_bool_vector_phi() != 0)
    return 1;
  if (test_sparse_feedback_partial_vector_load() != 0)
    return 1;
  std::puts("PASS: dxbc_spirv_repro (empty resolveFlattenedType, bool vec phi scalarize, sparse-feedback partial load)");
  return 0;
}
