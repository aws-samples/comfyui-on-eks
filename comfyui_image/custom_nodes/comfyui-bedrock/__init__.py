from .nodes.converse_text import NODE_CLASS_MAPPINGS as TEXT_MAPPINGS
from .nodes.converse_text import NODE_DISPLAY_NAME_MAPPINGS as TEXT_DISPLAY
from .nodes.converse_vision import NODE_CLASS_MAPPINGS as VISION_MAPPINGS
from .nodes.converse_vision import NODE_DISPLAY_NAME_MAPPINGS as VISION_DISPLAY
from .nodes.luma_video import NODE_CLASS_MAPPINGS as LUMA_MAPPINGS
from .nodes.luma_video import NODE_DISPLAY_NAME_MAPPINGS as LUMA_DISPLAY

# The Bedrock Stability nodes (inpaint, outpaint, upscale, remove background, control,
# search and replace/recolor, style transfer/guide, erase object) were removed: Stability AI
# moved every one of those Bedrock models to the Legacy state on 2026-11-09 (end of life
# 2027-05-09), and new customers cannot use Legacy models.
NODE_CLASS_MAPPINGS = {**TEXT_MAPPINGS, **VISION_MAPPINGS, **LUMA_MAPPINGS}
NODE_DISPLAY_NAME_MAPPINGS = {**TEXT_DISPLAY, **VISION_DISPLAY, **LUMA_DISPLAY}
__all__ = ["NODE_CLASS_MAPPINGS", "NODE_DISPLAY_NAME_MAPPINGS"]
