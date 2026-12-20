#!/usr/bin/env python3
"""File-based image processing worker for FocusMask.lua.

Operations:
  resize INPUT OUTPUT WIDTH HEIGHT
  analyze INPUT RESPONSE_NPY QUALITY METHOD LAP_WEIGHT TENENGRAD_WEIGHT
  render RESPONSE_NPY OVERLAY_PNG QUALITY METHOD SENSITIVITY OPACITY
  composite IMAGE ALPHA QUALITY OPACITY COLOR OUTPUT
  composite IMAGE ALPHA_PNG QUALITY OPACITY GREEN_PNG RED_PNG YELLOW_PNG CYAN_PNG MAGENTA_PNG WHITE_PNG
  render-markers GEOMETRY_JSON
  test-markers [OUTPUT_DIRECTORY]

The same positional interface can be implemented by the eventual bundled
processor executable.

Laplacian and sensitivity calculations mirror FocusMaskLab's algorithms.py,
sensitivity.py, and mask.py. Keep these operations in sync with those files.
"""

import sys
import json
import os
import time
import traceback

import cv2
import numpy as np


LAPLACIAN_PREFILTER_SIGMA = 0.45
RESPONSE_SMOOTHING_SIGMA = 0.55
LAPLACIAN_KERNEL = 3
TENENGRAD_KERNEL = 3
MULTISCALE_TENENGRAD_FINE_SIGMA = 0.45
MULTISCALE_TENENGRAD_COARSE_SIGMA = 1.4
MULTISCALE_TENENGRAD_COARSE_SUBTRACTION = 0.5
FOCUS_MASK_RECTANGLE_STROKE_SCALE = 0.72
MULTISCALE_TENENGRAD_VERSION = 1
NOISE_FLOOR_MAD_MULTIPLIER = 2.5
MAD_NORMAL_SCALE = 1.4826
NOISE_FLOOR_MAX = 0.95
RESPONSE_PERCENTILE = 99.5
SENSITIVITY_THRESHOLD_FRACTIONS = (
    0.90, 0.82, 0.74, 0.66, 0.58, 0.50, 0.42, 0.34, 0.26, 0.18
)
SENSITIVITY_FLOOR_FRACTIONS = (
    1.00, 0.96, 0.92, 0.88, 0.84, 0.80, 0.76, 0.72, 0.68, 0.64
)
OVERLAY_COLOR_ORDER = ("Green", "Red", "Yellow", "Cyan", "Magenta", "White")
OVERLAY_COLORS_RGB = {
    "Green": (0, 255, 0),
    "Red": (255, 0, 0 ),
    "Yellow": (255, 255, 0),
    "Cyan": (0, 220, 255),
    "Magenta": (255, 0, 255),
    "White": (255, 255, 255),
}


def emit_metrics(metrics):
    for key, value in metrics.items():
        if value is None:
            continue
        if isinstance(value, float):
            print("{}={:.12g}".format(key, value))
        else:
            print("{}={}".format(key, value))


def read_image(path):
    encoded = np.fromfile(path, dtype=np.uint8)
    image = cv2.imdecode(encoded, cv2.IMREAD_UNCHANGED)
    if image is None or image.size == 0:
        raise RuntimeError("OpenCV could not decode the input image: " + path)
    return image


def write_png(path, image):
    success, encoded = cv2.imencode(".png", image)
    if not success:
        raise RuntimeError("OpenCV could not encode PNG output: " + path)
    with open(path, "wb") as output_file:
        output_file.write(encoded.tobytes())


def resize_image(input_path, output_path, width, height):
    image = read_image(input_path)
    if width < 1 or height < 1:
        raise ValueError("Output dimensions must be positive")
    if width > image.shape[1] or height > image.shape[0]:
        raise ValueError("Upscaling is not allowed")
    resized = cv2.resize(
        image, (width, height), interpolation=cv2.INTER_AREA
    )
    write_png(output_path, resized)
    emit_metrics({
        "image_width": width,
        "image_height": height,
    })


def to_gray(image):
    if image.ndim == 2:
        return image
    if image.ndim != 3:
        raise ValueError("Input image has an unsupported number of dimensions")
    if image.shape[2] == 1:
        return image[:, :, 0]
    if image.shape[2] == 4:
        return cv2.cvtColor(image, cv2.COLOR_BGRA2GRAY)
    if image.shape[2] == 3:
        return cv2.cvtColor(image, cv2.COLOR_BGR2GRAY)
    raise ValueError("Input image has an unsupported channel count")


def analyze_image(input_path, response_path, quality, method,
                  laplacian_weight=0.5, tenengrad_weight=0.5):
    analysis_start = time.perf_counter()
    method_key = method.lower()
    if method_key not in (
            "laplacian", "tenengrad", "combined", "multi-scale tenengrad"):
        raise ValueError(
            "Method must be Laplacian, Tenengrad, Multi-scale Tenengrad, or Combined"
        )
    if (laplacian_weight < 0 or tenengrad_weight < 0
            or laplacian_weight + tenengrad_weight <= 0):
        raise ValueError("Combined weights must be nonnegative and have a positive sum")

    load_start = time.perf_counter()
    image = read_image(input_path)
    image_load_seconds = time.perf_counter() - load_start

    preprocessing_start = time.perf_counter()
    gray = to_gray(image).astype(np.float32) / 255.0
    if method_key != "multi-scale tenengrad":
        filtered = cv2.GaussianBlur(
            gray, (0, 0), sigmaX=LAPLACIAN_PREFILTER_SIGMA
        )
    else:
        filtered = None
    preprocessing_seconds = time.perf_counter() - preprocessing_start

    laplacian_seconds = None
    tenengrad_seconds = None
    combined_response_seconds = None
    multiscale_fine_seconds = None
    multiscale_coarse_seconds = None
    multiscale_normalization_seconds = None
    multiscale_response_seconds = None
    multiscale_statistics_seconds = None
    fine_response_p995 = None
    fine_normalized_mean = None
    fine_normalized_max = None
    coarse_response_p995 = None
    coarse_normalized_mean = None
    coarse_normalized_max = None
    subtraction_coefficient = None
    final_response_mean = None
    final_response_max = None
    final_response_p995 = None
    laplacian_response = None
    tenengrad_response = None

    if method_key in ("laplacian", "combined"):
        laplacian_start = time.perf_counter()
        laplacian = cv2.Laplacian(
            filtered, cv2.CV_32F, ksize=LAPLACIAN_KERNEL
        )
        laplacian_response = np.abs(laplacian)
        laplacian_seconds = time.perf_counter() - laplacian_start

    if method_key in ("tenengrad", "combined"):
        tenengrad_start = time.perf_counter()
        gx = cv2.Sobel(filtered, cv2.CV_32F, 1, 0, ksize=TENENGRAD_KERNEL)
        gy = cv2.Sobel(filtered, cv2.CV_32F, 0, 1, ksize=TENENGRAD_KERNEL)
        tenengrad_response = gx * gx + gy * gy
        tenengrad_seconds = time.perf_counter() - tenengrad_start

    if method_key == "laplacian":
        response = laplacian_response
    elif method_key == "tenengrad":
        response = tenengrad_response
    elif method_key == "multi-scale tenengrad":
        fine_start = time.perf_counter()
        fine_filtered = cv2.GaussianBlur(
            gray, (0, 0), sigmaX=MULTISCALE_TENENGRAD_FINE_SIGMA
        )
        fine_gx = cv2.Sobel(
            fine_filtered, cv2.CV_32F, 1, 0, ksize=TENENGRAD_KERNEL
        )
        fine_gy = cv2.Sobel(
            fine_filtered, cv2.CV_32F, 0, 1, ksize=TENENGRAD_KERNEL
        )
        fine_response = fine_gx * fine_gx + fine_gy * fine_gy
        multiscale_fine_seconds = time.perf_counter() - fine_start

        coarse_start = time.perf_counter()
        coarse_filtered = cv2.GaussianBlur(
            gray, (0, 0), sigmaX=MULTISCALE_TENENGRAD_COARSE_SIGMA
        )
        coarse_gx = cv2.Sobel(
            coarse_filtered, cv2.CV_32F, 1, 0, ksize=TENENGRAD_KERNEL
        )
        coarse_gy = cv2.Sobel(
            coarse_filtered, cv2.CV_32F, 0, 1, ksize=TENENGRAD_KERNEL
        )
        coarse_response = coarse_gx * coarse_gx + coarse_gy * coarse_gy
        multiscale_coarse_seconds = time.perf_counter() - coarse_start

        normalization_start = time.perf_counter()
        fine_normalized, fine_response_p995 = normalize_response(fine_response)
        coarse_normalized, coarse_response_p995 = normalize_response(coarse_response)
        multiscale_normalization_seconds = time.perf_counter() - normalization_start

        subtraction_coefficient = MULTISCALE_TENENGRAD_COARSE_SUBTRACTION
        multiscale_start = time.perf_counter()
        response = np.maximum(
            0.0,
            fine_normalized - subtraction_coefficient * coarse_normalized,
        ).astype(np.float32)
        multiscale_response_seconds = time.perf_counter() - multiscale_start

        statistics_start = time.perf_counter()
        fine_normalized_mean = float(np.mean(fine_normalized))
        fine_normalized_max = float(np.max(fine_normalized))
        coarse_normalized_mean = float(np.mean(coarse_normalized))
        coarse_normalized_max = float(np.max(coarse_normalized))
        final_response_mean = float(np.mean(response))
        final_response_max = float(np.max(response))
        final_response_p995 = float(np.percentile(response, RESPONSE_PERCENTILE))
        multiscale_statistics_seconds = time.perf_counter() - statistics_start
    else:
        combined_start = time.perf_counter()
        laplacian_normalized, _ = normalize_response(laplacian_response)
        tenengrad_normalized, _ = normalize_response(tenengrad_response)
        weight_sum = laplacian_weight + tenengrad_weight
        # Match FocusMaskLab.calculate_maps: normalize each component by its
        # own p99.5, then take the configured weighted average.
        response = (
            (laplacian_weight * laplacian_normalized
             + tenengrad_weight * tenengrad_normalized) / weight_sum
        ).astype(np.float32)
        # Store this weighted average as-is. The shared render_mask path then
        # applies the same final p99.5 normalization used by FocusMaskLab's
        # create_mask for every algorithm, including Combined.
        combined_response_seconds = time.perf_counter() - combined_start

    response_save_start = time.perf_counter()
    np.save(response_path, response, allow_pickle=False)
    response_save_seconds = time.perf_counter() - response_save_start
    analysis_total_seconds = time.perf_counter() - analysis_start

    emit_metrics({
        "quality": quality,
        "method": method,
        "image_width": image.shape[1],
        "image_height": image.shape[0],
        "image_load_seconds": image_load_seconds,
        "preprocessing_seconds": preprocessing_seconds,
        "laplacian_seconds": laplacian_seconds,
        "tenengrad_seconds": tenengrad_seconds,
        "combined_response_seconds": combined_response_seconds,
        "multiscale_fine_seconds": multiscale_fine_seconds,
        "multiscale_coarse_seconds": multiscale_coarse_seconds,
        "multiscale_normalization_seconds": multiscale_normalization_seconds,
        "multiscale_response_seconds": multiscale_response_seconds,
        "multiscale_statistics_seconds": multiscale_statistics_seconds,
        "fine_response_p995": fine_response_p995,
        "fine_normalized_mean": fine_normalized_mean,
        "fine_normalized_max": fine_normalized_max,
        "coarse_response_p995": coarse_response_p995,
        "coarse_normalized_mean": coarse_normalized_mean,
        "coarse_normalized_max": coarse_normalized_max,
        "subtraction_coefficient": subtraction_coefficient,
        "final_response_mean": final_response_mean,
        "final_response_max": final_response_max,
        "final_response_p995": final_response_p995,
        "response_save_seconds": response_save_seconds,
        "analysis_total_seconds": analysis_total_seconds,
    })


def normalize_response(response):
    """Scale by the 99.5th percentile and clip, matching FocusMaskLab."""
    values = np.asarray(response, dtype=np.float32)
    scale = float(np.percentile(values, RESPONSE_PERCENTILE))
    if not np.isfinite(scale) or scale <= 1e-12:
        return np.zeros_like(values, dtype=np.float32), scale
    return np.clip(values / scale, 0.0, 1.0).astype(np.float32), scale


def threshold_response(response, sensitivity):
    """Match FocusMaskLab's smoothed robust floor and levels 1 through 10."""
    if not isinstance(sensitivity, int) or not 1 <= sensitivity <= 10:
        raise ValueError("Sensitivity must be an integer from 1 to 10")

    smooth = cv2.GaussianBlur(
        response.astype(np.float32), (0, 0), sigmaX=RESPONSE_SMOOTHING_SIGMA
    )
    values = smooth[np.isfinite(smooth)]
    median = float(np.median(values)) if values.size else 0.0
    mad = float(np.median(np.abs(values - median))) if values.size else 0.0
    floor = min(NOISE_FLOOR_MAX, max(
        0.0, median + NOISE_FLOOR_MAD_MULTIPLIER * MAD_NORMAL_SCALE * mad
    ))
    peak = float(np.percentile(values, RESPONSE_PERCENTILE)) if values.size else 0.0
    peak = max(floor, peak)

    index = sensitivity - 1
    threshold = (
        floor * SENSITIVITY_FLOOR_FRACTIONS[index]
        + (peak - floor) * SENSITIVITY_THRESHOLD_FRACTIONS[index]
    )
    binary = smooth > threshold
    if peak <= 1e-12:
        binary[:] = False
    # FocusMaskLab sets morphology_iterations to zero, so none is applied.
    return binary, float(threshold), floor, peak


def render_mask(response_path, alpha_path, quality, method,
                sensitivity, opacity):
    if opacity < 0 or opacity > 1:
        raise ValueError("Opacity must be between 0 and 1")

    response_load_start = time.perf_counter()
    response = np.load(response_path, allow_pickle=False)
    if response.ndim != 2 or response.size == 0:
        raise ValueError("The cached sharpness response map is invalid")
    response_load_seconds = time.perf_counter() - response_load_start

    mask_start = time.perf_counter()
    normalized, response_p995 = normalize_response(response)
    selected, threshold, noise_floor, peak = threshold_response(
        normalized, sensitivity
    )
    coverage = float(np.count_nonzero(selected)) / float(selected.size)
    mask_seconds = time.perf_counter() - mask_start

    png_start = time.perf_counter()
    # Exact FocusMaskLab.create_mask alpha calculation: per-response strength,
    # multiplication by opacity and 255, then truncating uint8 conversion.
    span = max(1e-6, 1.0 - threshold)
    strength = np.clip((normalized - threshold) / span, 0.0, 1.0)
    alpha = (strength * opacity * 255).astype(np.uint8)
    alpha[~selected] = 0
    # Save only alpha; the color is applied later, independently of analysis.
    write_png(alpha_path, alpha)
    png_output_seconds = time.perf_counter() - png_start

    emit_metrics({
        "quality": quality,
        "method": method,
        "image_width": response.shape[1],
        "image_height": response.shape[0],
        "sensitivity": sensitivity,
        "response_p995": response_p995,
        "noise_floor": noise_floor,
        "peak": peak,
        "threshold": threshold,
        "coverage": coverage,
        "response_map_load_seconds": response_load_seconds,
        "mask_generation_seconds": mask_seconds,
        "png_output_seconds": png_output_seconds,
    })


def composite_variants(image_path, alpha_path, quality, opacity, composite_paths,
                       colors=OVERLAY_COLOR_ORDER):
    if opacity < 0 or opacity > 1:
        raise ValueError("Opacity must be between 0 and 1")
    if len(composite_paths) != len(colors):
        raise ValueError("One output path per requested color is required")

    image_load_start = time.perf_counter()
    image = read_image(image_path)
    alpha_map = read_image(alpha_path)
    if image.ndim == 2:
        image = cv2.cvtColor(image, cv2.COLOR_GRAY2BGR)
    elif image.ndim == 3 and image.shape[2] == 4:
        image = cv2.cvtColor(image, cv2.COLOR_BGRA2BGR)
    if image.ndim != 3 or image.shape[2] != 3:
        raise ValueError("The quality image must be grayscale, BGR, or BGRA")
    if alpha_map.ndim != 2:
        raise ValueError("The cached mask alpha must be a grayscale PNG")
    if image.shape[:2] != alpha_map.shape[:2]:
        raise ValueError("Quality image and mask alpha dimensions do not match")
    image_load_seconds = time.perf_counter() - image_load_start

    alpha = (alpha_map[:, :, np.newaxis].astype(np.float32) / 255.0) * opacity
    image_float = image.astype(np.float32)
    compositing_seconds = 0.0
    png_output_seconds = 0.0
    for color_name, path in zip(colors, composite_paths):
        red, green, blue = OVERLAY_COLORS_RGB[color_name]
        color_bgr = np.array((blue, green, red), dtype=np.float32).reshape(1, 1, 3)
        # Match the existing composite blend, preserving source pixels where
        # alpha is zero and keeping the alpha map independent of color.
        composite_start = time.perf_counter()
        composite = np.clip(
            image_float * (1.0 - alpha) + color_bgr * alpha,
            0, 255
        ).astype(np.uint8)
        compositing_seconds += time.perf_counter() - composite_start
        png_start = time.perf_counter()
        write_png(path, composite)
        png_output_seconds += time.perf_counter() - png_start
    emit_metrics({
        "quality": quality,
        "image_width": image.shape[1],
        "image_height": image.shape[0],
        "composite_count": len(colors),
        "opacity": opacity,
        "image_load_seconds": image_load_seconds,
        "compositing_seconds": compositing_seconds,
        "png_output_seconds": png_output_seconds,
    })


def _resolve_marker_asset_path(primitive):
    asset_path = primitive.get("assetPath") or primitive.get("relativeAssetPath")
    if not asset_path:
        raise ValueError("Every marker primitive must provide assetPath or relativeAssetPath")
    if os.path.isabs(asset_path):
        return asset_path
    # Lua returns relativeAssetPath relative to the plugin root. The worker
    # script is located at that root in both the development and packaged layout.
    return os.path.join(os.path.dirname(os.path.abspath(__file__)), asset_path)


def _as_bgra(image, description):
    if image.ndim == 2:
        bgr = cv2.cvtColor(image, cv2.COLOR_GRAY2BGR)
        alpha = np.full(image.shape, 255, dtype=np.uint8)
        return np.dstack((bgr, alpha))
    if image.ndim != 3:
        raise ValueError(description + " has an unsupported image shape")
    if image.shape[2] == 4:
        return image
    if image.shape[2] == 3:
        alpha = np.full(image.shape[:2], 255, dtype=np.uint8)
        return np.dstack((image, alpha))
    if image.shape[2] == 2:
        bgr = cv2.cvtColor(image[:, :, 0], cv2.COLOR_GRAY2BGR)
        return np.dstack((bgr, image[:, :, 1]))
    if image.shape[2] == 1:
        bgr = cv2.cvtColor(image[:, :, 0], cv2.COLOR_GRAY2BGR)
        alpha = np.full(image.shape[:2], 255, dtype=np.uint8)
        return np.dstack((bgr, alpha))
    raise ValueError(description + " must have 1, 2, 3, or 4 channels")


def _resize_premultiplied_bgra(asset, target_width, target_height):
    """Resize BGRA without color fringes at transparent edges."""
    source_height, source_width = asset.shape[:2]
    if target_width < 1 or target_height < 1:
        raise ValueError("Scaled marker asset dimensions must be positive")

    rgba = asset.astype(np.float32)
    alpha = rgba[:, :, 3:4] / 255.0
    premultiplied = np.concatenate((rgba[:, :, :3] * alpha, alpha * 255.0), axis=2)

    # Reduce each shrinking axis with INTER_AREA first. Then enlarge any
    # remaining axis with INTER_CUBIC, avoiding a single mixed-scale filter.
    reduced_width = min(source_width, target_width)
    reduced_height = min(source_height, target_height)
    if (reduced_width, reduced_height) != (source_width, source_height):
        premultiplied = cv2.resize(
            premultiplied, (reduced_width, reduced_height),
            interpolation=cv2.INTER_AREA,
        )
    if (target_width, target_height) != (reduced_width, reduced_height):
        premultiplied = cv2.resize(
            premultiplied, (target_width, target_height),
            interpolation=cv2.INTER_CUBIC,
        )

    resized_alpha = np.clip(premultiplied[:, :, 3:4] / 255.0, 0.0, 1.0)
    resized_color = np.clip(premultiplied[:, :, :3], 0.0,
                            resized_alpha * 255.0)
    return resized_color, resized_alpha[:, :, 0]


def _primitive_is_visible(marker, primitive):
    return (marker.get("included", True) is not False
            and marker.get("visible", True) is not False
            and primitive.get("included", True) is not False
            and primitive.get("visible", True) is not False)


def _render_solid_rectangle_markers(markers, output_width, output_height,
                                    scale_x, scale_y):
    """Draw geometry-only rectangles into an antialiased premultiplied BGRA layer."""
    layer = np.zeros((output_height, output_width, 4), dtype=np.uint8)
    scale_for_strokes = (scale_x * scale_y) ** 0.5
    marker_count = 0
    primitive_count = 0

    def output_point(point):
        if "u" in point and "v" in point:
            return (int(round(float(point["u"]) * output_width)),
                    int(round(float(point["v"]) * output_height)))
        return (int(round(float(point["x"]) * scale_x)),
                int(round(float(point["y"]) * scale_y)))

    for marker in markers:
        if marker.get("included", True) is False:
            continue
        rgb = marker.get("rectangleColorRgb")
        if not isinstance(rgb, dict):
            raise ValueError("Rectangle marker is missing resolved rectangleColorRgb")
        color = (int(rgb["b"]), int(rgb["g"]), int(rgb["r"]), 255)
        stroke_width = max(1, int(round(
            float(marker.get("rectangleStrokeWidth", 2)) * scale_for_strokes
            * FOCUS_MASK_RECTANGLE_STROKE_SCALE
        )))

        if marker.get("rectangleVisible") and marker.get("cornerMarker"):
            corners = marker.get("corners") or {}
            names = ("topLeft", "topRight", "bottomRight", "bottomLeft")
            if all(name in corners for name in names):
                polygon = np.asarray(
                    [output_point(corners[name]) for name in names],
                    dtype=np.int32,
                ).reshape((-1, 1, 2))
                cv2.polylines(layer, [polygon], True, color, stroke_width,
                              cv2.LINE_AA)
                primitive_count += 1
                marker_count += 1

        if marker.get("centerVisible") and marker.get("centerMarker"):
            center = marker.get("center")
            if center:
                radius = max(1, int(round(
                    float(marker.get("centerRadius", 3)) * scale_for_strokes
                )))
                cv2.circle(layer, output_point(center), radius, color, -1,
                           cv2.LINE_AA)
                primitive_count += 1
                marker_count += 1

    # OpenCV antialiases each channel against transparent black, so the RGB
    # channels in this layer already contain premultiplied color values.
    composite_start = time.perf_counter()
    source_alpha = layer[:, :, 3].astype(np.float32) / 255.0
    source_color = layer[:, :, :3].astype(np.float32)
    canvas_premultiplied = source_color
    canvas_alpha = source_alpha
    composite_seconds = time.perf_counter() - composite_start
    return canvas_premultiplied, canvas_alpha, marker_count, primitive_count, composite_seconds


def render_marker_descriptor(descriptor):
    """Render prepared Lua marker primitives and composite over the source.

    Descriptor shape:
      sourceImagePath, outputImagePath, [overlayImagePath], outputWidth,
      outputHeight, geometry (the returned getPreparedMarkerGeometry table).
    """
    source_path = descriptor.get("sourceImagePath")
    output_path = descriptor.get("outputImagePath")
    if not source_path or not output_path:
        raise ValueError("sourceImagePath and outputImagePath are required")

    geometry = descriptor.get("geometry")
    if not isinstance(geometry, dict):
        raise ValueError("geometry must be the table returned by the Lua geometry API")
    viewport_width = geometry.get("displayWidth")
    viewport_height = geometry.get("displayHeight")
    if (not isinstance(viewport_width, (int, float)) or viewport_width <= 0
            or not isinstance(viewport_height, (int, float)) or viewport_height <= 0):
        raise ValueError("geometry.displayWidth and displayHeight must be positive")

    image_load_start = time.perf_counter()
    source = read_image(source_path)
    if source.ndim == 2:
        source_bgr = cv2.cvtColor(source, cv2.COLOR_GRAY2BGR)
    elif source.ndim == 3 and source.shape[2] == 4:
        source_bgr = cv2.cvtColor(source, cv2.COLOR_BGRA2BGR)
    elif source.ndim == 3 and source.shape[2] == 3:
        source_bgr = source
    else:
        raise ValueError("Focus Mask source image must be grayscale, BGR, or BGRA")
    output_height, output_width = source_bgr.shape[:2]
    declared_width = descriptor.get("outputWidth", output_width)
    declared_height = descriptor.get("outputHeight", output_height)
    if declared_width != output_width or declared_height != output_height:
        raise ValueError("Declared output dimensions do not match the source image")
    scale_x = float(output_width) / float(viewport_width)
    scale_y = float(output_height) / float(viewport_height)
    image_load_seconds = time.perf_counter() - image_load_start

    canvas_premultiplied = np.zeros((output_height, output_width, 3), dtype=np.float32)
    canvas_alpha = np.zeros((output_height, output_width), dtype=np.float32)
    marker_load_seconds = 0.0
    marker_resize_seconds = 0.0
    marker_composite_seconds = 0.0
    marker_count = 0
    primitive_count = 0

    markers = geometry.get("markers") or []
    marker_style = geometry.get("markerStyle", "corner-icons")
    if marker_style == "solid-rectangles":
        (canvas_premultiplied, canvas_alpha, marker_count, primitive_count,
         marker_composite_seconds) = _render_solid_rectangle_markers(
            markers, output_width, output_height, scale_x, scale_y
        )
        markers_to_render = []
    elif marker_style == "corner-icons":
        markers_to_render = markers
    else:
        raise ValueError("Unsupported geometry markerStyle: " + str(marker_style))

    for marker in markers_to_render:
        if marker.get("included", True) is False or marker.get("visible", True) is False:
            continue
        for primitive in marker.get("primitives") or []:
            if not _primitive_is_visible(marker, primitive):
                continue
            if primitive.get("alreadyRotated") is not True:
                raise ValueError("Marker assets must be pre-rotated (alreadyRotated=true)")

            load_start = time.perf_counter()
            asset = _as_bgra(read_image(_resolve_marker_asset_path(primitive)),
                             "Marker asset")
            marker_load_seconds += time.perf_counter() - load_start

            asset_height, asset_width = asset.shape[:2]
            target_width = max(1, int(round(asset_width * scale_x)))
            target_height = max(1, int(round(asset_height * scale_y)))
            resize_start = time.perf_counter()
            premul_color, alpha = _resize_premultiplied_bgra(
                asset, target_width, target_height
            )
            marker_resize_seconds += time.perf_counter() - resize_start

            if "x" in primitive and "y" in primitive:
                marker_x = float(primitive["x"]) * scale_x
                marker_y = float(primitive["y"]) * scale_y
            elif "u" in primitive and "v" in primitive:
                marker_x = float(primitive["u"]) * output_width
                marker_y = float(primitive["v"]) * output_height
            else:
                raise ValueError("Primitive needs viewport x/y or normalized u/v")
            anchor_x = float(primitive.get("anchorX", 0)) * scale_x
            anchor_y = float(primitive.get("anchorY", 0)) * scale_y
            left = int(round(marker_x - anchor_x))
            top = int(round(marker_y - anchor_y))
            right = left + target_width
            bottom = top + target_height

            # Intersect destination and asset rectangles; this safely handles
            # every edge without relying on negative NumPy slice coordinates.
            dst_left = max(0, left)
            dst_top = max(0, top)
            dst_right = min(output_width, right)
            dst_bottom = min(output_height, bottom)
            if dst_left >= dst_right or dst_top >= dst_bottom:
                continue
            src_left = dst_left - left
            src_top = dst_top - top
            src_right = src_left + (dst_right - dst_left)
            src_bottom = src_top + (dst_bottom - dst_top)

            source_alpha = alpha[src_top:src_bottom, src_left:src_right, np.newaxis]
            source_color = premul_color[src_top:src_bottom, src_left:src_right, :]
            dest_color = canvas_premultiplied[dst_top:dst_bottom, dst_left:dst_right, :]
            dest_alpha = canvas_alpha[dst_top:dst_bottom, dst_left:dst_right]
            composite_start = time.perf_counter()
            dest_color[:] = source_color + dest_color * (1.0 - source_alpha)
            dest_alpha[:] = (source_alpha[:, :, 0]
                             + dest_alpha * (1.0 - source_alpha[:, :, 0]))
            marker_composite_seconds += time.perf_counter() - composite_start
            marker_count += 1
            primitive_count += 1

    png_start = time.perf_counter()
    straight_color = np.zeros_like(canvas_premultiplied)
    nonzero_alpha = canvas_alpha > 1e-8
    straight_color[nonzero_alpha] = (
        canvas_premultiplied[nonzero_alpha] / canvas_alpha[nonzero_alpha, np.newaxis]
    )
    overlay = np.dstack((
        np.clip(straight_color, 0, 255).astype(np.uint8),
        np.clip(canvas_alpha * 255.0, 0, 255).astype(np.uint8),
    ))
    overlay_path = descriptor.get("overlayImagePath")
    if not overlay_path:
        output_root, _ = os.path.splitext(output_path)
        overlay_path = output_root + ".markers.png"
    write_png(overlay_path, overlay)

    composite = np.clip(
        source_bgr.astype(np.float32) * (1.0 - canvas_alpha[:, :, np.newaxis])
        + canvas_premultiplied,
        0, 255,
    ).astype(np.uint8)
    write_png(output_path, composite)
    png_output_seconds = time.perf_counter() - png_start

    emit_metrics({
        "operation": "render-markers",
        "image_width": output_width,
        "image_height": output_height,
        "viewport_width": viewport_width,
        "viewport_height": viewport_height,
        "marker_scale_x": scale_x,
        "marker_scale_y": scale_y,
        "markers_composited": marker_count,
        "primitives_composited": primitive_count,
        "source_load_seconds": image_load_seconds,
        "marker_asset_load_seconds": marker_load_seconds,
        "marker_resize_seconds": marker_resize_seconds,
        "marker_compositing_seconds": marker_composite_seconds,
        "png_output_seconds": png_output_seconds,
        "overlay_path": overlay_path,
        "output_path": output_path,
    })


def _test_geometry_descriptor(source_path, output_dir, output_width, output_height,
                              marker_style="corner-icons"):
    viewport_width, viewport_height = 400, 300
    marker_specs = [
        ("red-fat", "corner/red/normal_fat_0.png", 104, 85, 23, 23, 0),
        ("blue-rotated", "corner/blue/normal_90.png", 245, 128, 18, 27, 90),
        ("green-center", "center/green/normal.png", 315, 218, 23, 23, 0),
        # This marker intentionally extends beyond the left/top edges.
        ("yellow-clipped", "corner/yellow/normal_270.png", 5, 6, 25, 19, 270),
    ]
    markers = []
    for marker_id, asset_relative, x, y, anchor_x, anchor_y, rotation in marker_specs:
        marker = {
            "markerType": marker_id,
            "templateId": marker_id,
            "included": True,
            "visible": True,
            "primitives": [{
                "type": "center" if marker_id == "green-center" else "topLeft",
                "assetPath": os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                           "assets", "imgs", asset_relative),
                "relativeAssetPath": os.path.join("assets", "imgs", asset_relative),
                "x": x,
                "y": y,
                "u": float(x) / viewport_width,
                "v": float(y) / viewport_height,
                "anchorX": anchor_x,
                "anchorY": anchor_y,
                "assetRotation": rotation,
                "alreadyRotated": True,
                "included": True,
                "visible": True,
            }],
        }
        box_left, box_top = x - 28, y - 22
        box_right, box_bottom = x + 28, y + 22
        marker["center"] = {
            "x": x, "y": y,
            "u": float(x) / viewport_width,
            "v": float(y) / viewport_height,
        }
        marker["corners"] = {}
        for corner_name, corner_x, corner_y in (
                ("topLeft", box_left, box_top),
                ("topRight", box_right, box_top),
                ("bottomRight", box_right, box_bottom),
                ("bottomLeft", box_left, box_bottom)):
            marker["corners"][corner_name] = {
                "x": corner_x, "y": corner_y,
                "u": float(corner_x) / viewport_width,
                "v": float(corner_y) / viewport_height,
            }
        marker["rectangleColorRgb"] = {
            "red-fat": {"r": 255, "g": 0, "b": 0},
            "blue-rotated": {"r": 0, "g": 0, "b": 255},
            "green-center": {"r": 0, "g": 255, "b": 0},
            "yellow-clipped": {"r": 255, "g": 255, "b": 0},
        }[marker_id]
        marker["rectangleStrokeWidth"] = 3 if marker_id == "red-fat" else 2
        marker["rectangleVisible"] = marker_id != "green-center"
        marker["centerVisible"] = marker_id == "green-center"
        marker["centerRadius"] = 3
        if marker_id != "green-center":
            marker["cornerMarker"] = {"fileTemplate": "test-corner"}
        else:
            marker["centerMarker"] = {"fileTemplate": "test-center"}
        markers.append(marker)
    # This descriptor proves preference-excluded markers are ignored.
    markers.append({
        "markerType": "af_inactive",
        "included": False,
        "visible": False,
        "primitives": [{
            "assetPath": os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                       "assets", "imgs", "corner", "grey", "normal_0.png"),
            "x": 180, "y": 60, "anchorX": 23, "anchorY": 23,
            "alreadyRotated": True, "included": False, "visible": False,
        }],
    })
    output_base = "markers-{}-{}x{}".format(
        marker_style, output_width, output_height
    )
    return {
        "sourceImagePath": source_path,
        "outputImagePath": os.path.join(output_dir, output_base + ".png"),
        "overlayImagePath": os.path.join(output_dir, output_base + "-overlay.png"),
        "outputWidth": output_width,
        "outputHeight": output_height,
        "geometry": {
            "coordinateSpace": "display-viewport",
            "displayWidth": viewport_width,
            "displayHeight": viewport_height,
            "markerStyle": marker_style,
            "inactivePointsVisible": False,
            "markers": markers,
        },
    }


def run_marker_self_test(output_dir):
    os.makedirs(output_dir, exist_ok=True)
    width, height = 400, 300
    yy, xx = np.mgrid[0:height, 0:width]
    source = np.empty((height, width, 3), dtype=np.uint8)
    source[:, :, 0] = (xx * 255 // width).astype(np.uint8)
    source[:, :, 1] = (yy * 255 // height).astype(np.uint8)
    source[:, :, 2] = ((xx + yy) * 255 // (width + height)).astype(np.uint8)
    cv2.circle(source, (200, 150), 55, (45, 70, 180), -1, cv2.LINE_AA)
    base_source_path = os.path.join(output_dir, "marker-test-source-400x300.png")
    write_png(base_source_path, source)

    for output_width, output_height in ((400, 300), (800, 600)):
        source_path = base_source_path
        if (output_width, output_height) != (width, height):
            source_path = os.path.join(
                output_dir,
                "marker-test-source-{}x{}.png".format(output_width, output_height),
            )
            enlarged_source = cv2.resize(
                source, (output_width, output_height),
                interpolation=cv2.INTER_CUBIC,
            )
            write_png(source_path, enlarged_source)
        for marker_style in ("corner-icons", "solid-rectangles"):
            descriptor = _test_geometry_descriptor(
                source_path, output_dir, output_width, output_height, marker_style
            )
            descriptor_path = os.path.join(
                output_dir,
                "markers-{}-{}x{}.json".format(
                    marker_style, output_width, output_height
                ),
            )
            with open(descriptor_path, "w", encoding="utf-8") as descriptor_file:
                json.dump(descriptor, descriptor_file, indent=2)
            print("Test descriptor: " + descriptor_path)
            render_marker_descriptor(descriptor)


def render_markers_from_json(json_path):
    with open(json_path, "r", encoding="utf-8") as descriptor_file:
        descriptor = json.load(descriptor_file)
    render_marker_descriptor(descriptor)


def main(argv):
    if len(argv) < 2:
        raise ValueError("An operation is required")
    operation = argv[1]

    if operation == "test-markers" and len(argv) in (2, 3):
        output_dir = argv[2] if len(argv) == 3 else os.path.join(
            os.getcwd(), "focusmask-marker-test"
        )
        run_marker_self_test(output_dir)
    elif operation == "render-markers" and len(argv) == 3:
        render_markers_from_json(argv[2])
    elif operation == "resize" and len(argv) == 6:
        resize_image(argv[2], argv[3], int(argv[4]), int(argv[5]))
    elif operation == "analyze" and len(argv) == 8:
        analyze_image(argv[2], argv[3], argv[4], argv[5],
                      float(argv[6]), float(argv[7]))
    elif operation == "render" and len(argv) == 8:
        render_mask(argv[2], argv[3], argv[4], argv[5],
                    int(argv[6]), float(argv[7]))
    elif operation == "composite" and len(argv) == 8:
        if argv[6] not in OVERLAY_COLOR_ORDER:
            raise ValueError("Invalid overlay color")
        composite_variants(argv[2], argv[3], argv[4], float(argv[5]), [argv[7]], (argv[6],))
    elif operation == "composite" and len(argv) == 12:
        composite_variants(argv[2], argv[3], argv[4], float(argv[5]), argv[6:12])
    else:
        raise ValueError("Invalid operation or argument count")


if __name__ == "__main__":
    try:
        main(sys.argv)
    except Exception:
        traceback.print_exc(file=sys.stderr)
        sys.exit(1)
