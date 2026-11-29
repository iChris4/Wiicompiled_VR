"""Apply Aurora's Metal Dawn patch to the pinned Dawn source tree (the Apple Vision Pro build).

- Rasterization rate maps (aurora_rrm.inc): Aurora's foveated eye render passes are drawn through
  the map CompositorServices hands out with each frame, with their viewports and scissors in the
  map's logical screen. Used by visionos/Build-VisionOSDawn.sh.
- A queue wait on a shared event (the same file): Aurora's headset eyes wait on the GPU for the
  compositor's previous composite.

The Vulkan patches (apply.py) are separate, so the Quest's Dawn package does not change with this
one. Every edit is anchored on Dawn source text, asserts that the anchor exists, and is skipped
when it is already applied, so the script can run again on a patched tree.

    python3 apply_metal.py DAWN_SOURCE_DIR   applies the patch
    python3 apply_metal.py --files            prints the Dawn files it edits, relative to the tree
"""
from pathlib import Path
import shutil, sys

# The Dawn sources the edits below change; Build-VisionOSDawn.sh restores them from the source
# archive before applying, so a changed patch never lands on top of an older one.
EDITED = [
    "src/dawn/native/Commands.h",
    "src/dawn/native/CommandEncoder.cpp",
    "src/dawn/native/metal/BackendMTL.mm",
    "src/dawn/native/metal/CommandBufferMTL.mm",
    "src/dawn/native/metal/DeviceMTL.mm",
]

if len(sys.argv) == 2 and sys.argv[1] == "--files":
    print("\n".join(EDITED))
    sys.exit(0)

root = Path(sys.argv[1]).resolve()
here = Path(__file__).resolve().parent
native = root / "src/dawn/native"
metal = native / "metal"
include = here.parent.parent / "include/aurora"


def read(path):
    with open(path, encoding="utf-8", newline="") as f:
        return f.read()


def write(path, text):
    with open(path, "w", encoding="utf-8", newline="") as f:
        f.write(text)


def insert(path, anchor, text, after=True):
    """Insert `text` after (or before) the one occurrence of `anchor` unless it is already there."""
    s = read(path)
    if text in s:
        return
    assert s.count(anchor) == 1, f"{path.name}: expected one occurrence of {anchor!r}"
    s = s.replace(anchor, anchor + text if after else text + anchor, 1)
    write(path, s)


shutil.copyfile(here / "aurora_rrm.h", native / "aurora_rrm.h")
for name in ("aurora_rrm_metal.h", "aurora_rrm.inc"):
    shutil.copyfile(here / name, metal / name)
shutil.copyfile(include / "dawn_rrm_abi.h", metal / "aurora_dawn_rrm_abi.h")

# The binding a render pass is begun with travels in its command.
insert(native / "Commands.h", '#include "src/dawn/common/Ref.h"\n',
       '#include "src/dawn/native/aurora_rrm.h"\n')
insert(native / "Commands.h",
       "    Ref<QuerySetBase> occlusionQuerySet;\n    TimestampWrites timestampWrites;\n",
       "\n"
       "    // Aurora: the rasterization rate map the pass is drawn through, and its logical screen,\n"
       "    // captured when the pass was begun (aurora_rrm.inc).\n"
       "    Ref<RefCounted> auroraRateMap;\n"
       "    uint32_t auroraLogicalWidth = 0;\n"
       "    uint32_t auroraLogicalHeight = 0;\n")

# CommandEncoder::BeginRenderPass captures it. The pass encoder then checks scissors against the
# logical screen; the command keeps the attachments' own render area.
insert(native / "CommandEncoder.cpp", "            cmd->renderArea = renderArea;\n",
       "\n"
       "            // Aurora: a rasterization rate map bound to the first color attachment\n"
       "            // (aurora_rrm.inc). The pass draws in the map's logical screen.\n"
       "            for (auto i : cmd->attachmentState->GetColorAttachmentsMask()) {\n"
       "                cmd->auroraRateMap =\n"
       "                    AuroraRrmCapture(device, descColorAttachments[i].view, &cmd->auroraLogicalWidth,\n"
       "                                     &cmd->auroraLogicalHeight);\n"
       "                break;\n"
       "            }\n"
       "            if (cmd->auroraRateMap.Get() != nullptr) {\n"
       "                renderArea = {0, 0, cmd->auroraLogicalWidth, cmd->auroraLogicalHeight};\n"
       "            }\n")

# The Metal backend: the implementation, the map on the pass descriptor, the pass's first viewport
# and scissor, and the bindings dropped with the device.
p = metal / "BackendMTL.mm"
s = read(p)
if '#include "aurora_rrm.inc"' not in s:
    write(p, s + '\n#include "aurora_rrm.inc"\n')

insert(metal / "CommandBufferMTL.mm", '#include "src/dawn/native/metal/CommandBufferMTL.h"\n',
       '#include "src/dawn/native/metal/aurora_rrm_metal.h"\n')
insert(metal / "CommandBufferMTL.mm",
       "    return descriptorRef;\n}\n\nvoid EncodeEmptyBlitEncoderForWriteTimestamp",
       "    // Aurora: an eye pass drawn through a rasterization rate map (aurora_rrm.inc).\n"
       "    if (renderPass->auroraRateMap.Get() != nullptr) {\n"
       "        descriptor.rasterizationRateMap = AuroraRrmMapOf(renderPass->auroraRateMap.Get());\n"
       "    }\n\n",
       after=False)
insert(metal / "CommandBufferMTL.mm",
       '    SetDebugName(GetDevice(), encoder, "Dawn_RenderPassEncoder", renderPassCmd->label);\n',
       "\n"
       "    // Aurora: a pass drawn through a rasterization rate map starts with the map's logical\n"
       "    // screen as its viewport and scissor, the WebGPU defaults in that screen's pixels; Metal's\n"
       "    // own would be the attachment's (aurora_rrm.inc).\n"
       "    if (renderPassCmd->auroraRateMap.Get() != nullptr) {\n"
       "        const double logicalWidth = renderPassCmd->auroraLogicalWidth;\n"
       "        const double logicalHeight = renderPassCmd->auroraLogicalHeight;\n"
       "        [encoder setViewport:MTLViewport{0.0, 0.0, logicalWidth, logicalHeight, 0.0, 1.0}];\n"
       "        [encoder setScissorRect:MTLScissorRect{0, 0, renderPassCmd->auroraLogicalWidth,\n"
       "                                               renderPassCmd->auroraLogicalHeight}];\n"
       "    }\n")

insert(metal / "DeviceMTL.mm", '#include "src/dawn/native/metal/DeviceMTL.h"\n',
       '#include "src/dawn/native/metal/aurora_rrm_metal.h"\n')
insert(metal / "DeviceMTL.mm",
       "void Device::DestroyImpl(DestroyReason reason) {\n    DAWN_ASSERT(GetState() == State::Disconnected);\n",
       "    // Aurora: the rate map bindings hold views of this device (aurora_rrm.inc).\n"
       "    AuroraRrmDestroy(this);\n")
