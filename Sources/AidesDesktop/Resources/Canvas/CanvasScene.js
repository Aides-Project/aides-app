// Runs in a private content world on the host's empty, offline page.
// The host passes validated data as an argument. No HTML or script comes from the work.
(() => {
  "use strict";
  if (THREE.REVISION !== "180") throw Error("Unexpected renderer revision");
  const canvas = document.querySelector("canvas");
  const context = canvas.getContext("webgl2", {
    antialias: false, alpha: false, preserveDrawingBuffer: false,
    powerPreference: "low-power", stencil: false
  });
  if (!context) throw Error("No WebGL 2");
  const renderer = new THREE.WebGLRenderer({ canvas, context });
  const camera = new THREE.PerspectiveCamera(45, 1, 0.01, 5000);
  const world = new THREE.Scene();
  const light = new THREE.DirectionalLight(0xffffff, 2.4);
  light.position.set(5, 7, 4);
  world.add(light, new THREE.AmbientLight(0xffffff, 1.1));
  const zero = [0, 0, 0];
  let spec, nodes = [], seconds = 0, paused = true, active = true, animated = false;
  let yaw = 0, pitch = 0, zoom = 1, drag, last, animation, dirty = false;
  const geometries = {
    sphere: () => new THREE.SphereGeometry(1, 24, 16),
    box: () => new THREE.BoxGeometry(), plane: () => new THREE.PlaneGeometry(),
    cylinder: () => new THREE.CylinderGeometry(1, 1, 1, 24),
    cone: () => new THREE.ConeGeometry(1, 1, 24),
    torus: () => new THREE.TorusGeometry(1, 0.06, 12, 48),
    ring: () => new THREE.RingGeometry(0.9, 1, 48)
  };

  function clear() {
    for (const {pivot, object} of nodes) {
      pivot.removeFromParent();
      object.geometry?.dispose();
      object.material?.dispose();
    }
    nodes = [];
  }

  function build(data) {
    const color = data.color ?? "#69aaf6";
    const pivot = new THREE.Group();
    let object;
    if (data.shape === "group") {
      object = new THREE.Group();
    } else if (data.shape === "line") {
      const path = new THREE.BufferGeometry().setFromPoints(data.points.map(p => new THREE.Vector3(...p)));
      object = new THREE.Line(path, new THREE.LineBasicMaterial({color}));
    } else {
      const Material = data.unlit ? THREE.MeshBasicMaterial : THREE.MeshLambertMaterial;
      object = new THREE.Mesh(geometries[data.shape](), new Material({color, wireframe: !!data.wireframe}));
    }
    (data.parent == null ? world : nodes[data.parent].object).add(pivot);
    pivot.add(object);
    object.scale.fromArray(data.scale ?? [1, 1, 1]);
    object.position.fromArray(data.position ?? zero);
    nodes.push({pivot, object, data});
    if (data.orbit || data.spin?.some(Boolean) || data.frames) animated = true;
  }

  function draw() {
    if (!active || context.isContextLost()) throw Error("Renderer stopped");
    const w = Math.max(canvas.clientWidth, 1), h = Math.max(canvas.clientHeight, 1);
    const ratio = Math.min(2, devicePixelRatio, 2048 / w, 2048 / h, Math.sqrt(2073600 / (w * h)));
    const width = Math.max(1, Math.floor(w * ratio)), height = Math.max(1, Math.floor(h * ratio));
    if (width !== canvas.width || height !== canvas.height) renderer.setSize(width, height, false);
    camera.aspect = w / h;
    const view = spec.camera ?? {};
    const target = view.target ?? zero;
    const angle = (view.yaw ?? 0) + yaw;
    const elevation = Math.min(1.55, Math.max(-1.55, (view.pitch ?? 0.32) + pitch));
    const radius = Math.min(2000, Math.max(0.1, (view.distance ?? 8) * zoom));
    camera.position.setFromSphericalCoords(radius, Math.PI / 2 - elevation, angle);
    camera.position.add(new THREE.Vector3(...target));
    camera.lookAt(...target);
    camera.fov = view.fov ?? 45;
    camera.updateProjectionMatrix();
    const t = spec.duration ? seconds % spec.duration / spec.duration : 0;
    for (const {pivot, object, data} of nodes) {
      pivot.rotation.y = (data.orbit ?? 0) * seconds;
      const base = data.rotation ?? zero, spin = data.spin ?? zero;
      object.rotation.set(base[0] + seconds * spin[0], base[1] + seconds * spin[1], base[2] + seconds * spin[2]);
      if (data.frames) {
        const i = data.frames.findIndex((frame, index) => index > 0 && frame.t >= t);
        const a = data.frames[i - 1], b = data.frames[i];
        object.position.fromArray(a.position).lerp(new THREE.Vector3(...b.position), (t - a.t) / (b.t - a.t));
      }
    }
    renderer.render(world, camera);
    dirty = false;
  }

  function playing() {
    return !paused && animated && spec.speed !== 0;
  }
  function schedule() {
    if (active && spec && !document.hidden && !animation && (dirty || playing())) {
      animation = requestAnimationFrame(tick);
    }
  }
  function tick(now) {
    animation = undefined;
    if (!active || document.hidden) return;
    if (last == null || now - last >= 32) {
      if (last != null && playing()) seconds += Math.min(now - last, 80) * (spec.speed ?? 1) / 1000;
      last = now;
      try { draw(); } catch { stop(); return; }
    }
    schedule();
  }
  function invalidate() { dirty = true; schedule(); }
  function move(dx, dy, factor) {
    yaw += dx;
    pitch = Math.min(3.1, Math.max(-3.1, pitch + dy));
    zoom = Math.min(8, Math.max(0.125, zoom * factor));
    invalidate();
  }
  function stop() {
    if (!active) return;
    active = false;
    cancelAnimationFrame(animation);
    clear();
    renderer.dispose();
    if (!context.isContextLost()) renderer.forceContextLoss();
  }
  canvas.addEventListener("webglcontextlost", stop);
  canvas.addEventListener("pointerdown", e => {
    if (!e.isPrimary || e.button !== 0) return;
    canvas.setPointerCapture(e.pointerId);
    drag = [e.clientX, e.clientY];
  });
  canvas.addEventListener("pointermove", e => {
    if (!drag || !canvas.hasPointerCapture(e.pointerId)) return;
    move((drag[0] - e.clientX) * 0.009, (e.clientY - drag[1]) * 0.009, 1);
    drag = [e.clientX, e.clientY];
  });
  canvas.addEventListener("lostpointercapture", () => { drag = undefined; });
  window.addEventListener("resize", invalidate);
  document.addEventListener("visibilitychange", () => {
    last = undefined;
    invalidate();
  });
  for (const name of ["drop", "dragover", "contextmenu", "copy", "paste", "cut"]) {
    document.addEventListener(name, e => e.preventDefault());
  }
  globalThis.sceneHost = Object.freeze({
    apply(data, freeze) {
      if (data) {
        clear();
        spec = data;
        renderer.setClearColor(spec.background ?? "#101827");
        animated = false;
        for (const node of spec.nodes) build(node);
      }
      paused = freeze;
      last = undefined;
      draw();
      schedule();
      return true;
    },
    move,
    reset() { yaw = pitch = seconds = 0; zoom = 1; invalidate(); },
    healthy() { return active && !context.isContextLost(); },
    png() {
      draw();
      const url = canvas.toDataURL("image/png");
      if (!url.startsWith("data:image/png;base64,")) throw Error("PNG unavailable");
      return url.slice(22);
    },
    stop
  });
})();
