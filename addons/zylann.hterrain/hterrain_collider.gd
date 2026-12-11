@tool

# [Project change] Near holes, how many cells a side each tile of the collider has (see _add_tiles).
const HOLE_TILE := 64

# [Project change] More than one where there are holes.
var _shape_rids: Array[RID] = []
var _body_rid := RID()
var _terrain_transform := Transform3D()
var _terrain_data : HTerrainData = null
var _logger = HT_Logger.get_for(self)

func _init(attached_node: Node, initial_layer: int, initial_mask: int) -> void:
	_logger.debug("HTerrainCollider: creating body")
	assert(attached_node != null)
	var shape_rid := PhysicsServer3D.heightmap_shape_create()
	_shape_rids.append(shape_rid)
	_body_rid = PhysicsServer3D.body_create()
	PhysicsServer3D.body_set_mode(_body_rid, PhysicsServer3D.BODY_MODE_STATIC)

	PhysicsServer3D.body_set_collision_layer(_body_rid, initial_layer)
	PhysicsServer3D.body_set_collision_mask(_body_rid, initial_mask)

	# TODO This is an attempt to workaround https://github.com/godotengine/godot/issues/24390
	PhysicsServer3D.body_set_ray_pickable(_body_rid, false)

	# Assigng dummy data
	# TODO This is a workaround to https://github.com/godotengine/godot/issues/25304
	PhysicsServer3D.shape_set_data(shape_rid, {
		"width": 2,
		"depth": 2,
		"heights": PackedFloat64Array([0, 0, 0, 0]) if _is_double_precision_build() else PackedFloat32Array([0, 0, 0, 0]),
		"min_height": -1,
		"max_height": 1
	})

	PhysicsServer3D.body_add_shape(_body_rid, shape_rid)
	
	# This makes collision hits report the provided object as `collider`
	PhysicsServer3D.body_attach_object_instance_id(_body_rid, attached_node.get_instance_id())


static func _is_double_precision_build() -> bool:
	return ProjectSettings.get_setting("application/config/features").has("Double Precision")


static func _packed32_to_packed64(p32: PackedFloat32Array) -> PackedFloat64Array:
	# This is a slower brute-force method as a workaround to double-precision builds requiring PackedFloat64Array. Otherwise, colliders would fail to build on double-precision builds entirely.
	# In an ideal world Godot would be updated to accept a PackedFloat32Array since it uses it under the hood anyways
	var p64 = PackedFloat64Array();
	p64.resize(p32.size())
	for i in p32.size():
		p64.set(i, p32[i]);
	return p64;


func set_collision_layer(layer: int) -> void:
	PhysicsServer3D.body_set_collision_layer(_body_rid, layer)


func set_collision_mask(mask: int) -> void:
	PhysicsServer3D.body_set_collision_mask(_body_rid, mask)


func update_physics_material(physics_material: PhysicsMaterial) -> void:
	# Logic based on Godot `static_body.cpp`
	
	var ps := PhysicsServer3D
	if physics_material == null:
		# Reset to defaults
		ps.body_set_param(_body_rid, PhysicsServer3D.BODY_PARAM_BOUNCE, 0)
		ps.body_set_param(_body_rid, PhysicsServer3D.BODY_PARAM_FRICTION, 1)
	
	else:
		var bounce := physics_material.bounce
		if physics_material.absorbent:
			bounce = -bounce
		ps.body_set_param(_body_rid, PhysicsServer3D.BODY_PARAM_BOUNCE, bounce)
		
		var friction := physics_material.friction
		if physics_material.rough:
			friction = -friction
		ps.body_set_param(_body_rid, PhysicsServer3D.BODY_PARAM_FRICTION, friction)


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE:
		_logger.debug("Destroy HTerrainCollider")
		PhysicsServer3D.free_rid(_body_rid)
		# The shape needs to be freed after the body, otherwise the engine crashes
		for shape_rid in _shape_rids:
			PhysicsServer3D.free_rid(shape_rid)


func set_transform(transform: Transform3D) -> void:
	assert(_body_rid != RID())
	_terrain_transform = transform
	_update_transform()


func set_world(world: World3D) -> void:
	assert(_body_rid != RID())
	PhysicsServer3D.body_set_space(_body_rid, world.get_space() if world != null else RID())


func create_from_terrain_data(terrain_data: HTerrainData) -> void:
	assert(terrain_data != null)
	assert(not terrain_data.is_locked())
	_logger.debug("HTerrainCollider: setting up heightmap")

	_terrain_data = terrain_data

	var aabb := terrain_data.get_aabb()

	var width := terrain_data.get_resolution()
	var depth := terrain_data.get_resolution()
	var height := aabb.size.y

	# [Project change] Holes: wherever the colour map's alpha is under a half (where the shaders
	# don't draw), there's no ground to collide with. For tunnel mouths and waterfalls.
	var heights := terrain_data.get_all_heights()
	var holes := _find_holes(terrain_data, width, depth)
	PhysicsServer3D.body_clear_shapes(_body_rid)
	for shape_rid in _shape_rids:
		PhysicsServer3D.free_rid(shape_rid)
	_shape_rids.clear()
	if holes.is_empty():
		_add_heightmap(heights, width, depth, aabb, Vector3.ZERO)
	else:
		_add_tiles(heights, holes, width, depth, aabb)

	_update_transform()


# [Project change] A byte for each height, 1 for a hole, or nothing if there aren't any.
func _find_holes(terrain_data: HTerrainData, width: int, depth: int) -> PackedByteArray:
	var colors := terrain_data.get_image(HTerrainData.CHANNEL_COLOR)
	# In game the colour map's only loaded as a texture (the image is kept in the editor alone).
	if colors == null and terrain_data.get_texture(HTerrainData.CHANNEL_COLOR) != null:
		colors = terrain_data.get_texture(HTerrainData.CHANNEL_COLOR).get_image()
		if colors != null and colors.is_compressed():
			colors.decompress()
	if colors == null or colors.get_width() != width or colors.get_height() != depth \
			or colors.detect_alpha() == Image.ALPHA_NONE:
		return PackedByteArray()
	if colors.get_format() != Image.FORMAT_RGBA8:
		colors = colors.duplicate()
		colors.convert(Image.FORMAT_RGBA8)
	var data := colors.get_data()
	var holes := PackedByteArray()
	holes.resize(width * depth)
	var any := false
	for k in width * depth:
		if data[k * 4 + 3] < 128:
			holes[k] = 1
			any = true
	return holes if any else PackedByteArray()


# [Project change] A heightmap can only have a hole by a height of NaN, and the physics engine warns
# of every triangle it meets with a NaN in it, which is thousands a second near one. So with holes
# the ground's in tiles: heightmaps, and where a tile touches a hole, a mesh of the triangles a
# heightmap would have, without those that touch one. The same ground, cut out in the same places.
func _add_tiles(heights: PackedFloat32Array, holes: PackedByteArray, width: int, depth: int, aabb: AABB) -> void:
	var z0 := 0
	while z0 < depth - 1:
		var z1 := mini(z0 + HOLE_TILE, depth - 1)
		var x0 := 0
		while x0 < width - 1:
			var x1 := mini(x0 + HOLE_TILE, width - 1)
			# Shape transforms lose a terrain's scale, but this one's only a move: the body has the
			# scale (see _update_transform), which applies to it too.
			var offset := Vector3((x0 + x1 - width + 1) * 0.5, 0.0, (z0 + z1 - depth + 1) * 0.5)
			var tile := PackedFloat32Array()
			var holed := false
			for z in range(z0, z1 + 1):
				var row := z * width
				tile.append_array(heights.slice(row + x0, row + x1 + 1))
				holed = holed or holes.slice(row + x0, row + x1 + 1).has(1)
			if holed:
				_add_mesh(heights, holes, width, x0, x1, z0, z1, offset)
			else:
				_add_heightmap(tile, x1 - x0 + 1, z1 - z0 + 1, aabb, offset)
			x0 = x1
		z0 = z1


func _add_heightmap(heights: PackedFloat32Array, width: int, depth: int, aabb: AABB, offset: Vector3) -> void:
	var shape_rid := PhysicsServer3D.heightmap_shape_create()
	PhysicsServer3D.shape_set_data(shape_rid, {
		"width": width,
		"depth": depth,
		"heights": _packed32_to_packed64(heights) if _is_double_precision_build() else heights,
		"min_height": aabb.position.y,
		"max_height": aabb.end.y
	})
	_shape_rids.append(shape_rid)
	PhysicsServer3D.body_add_shape(_body_rid, shape_rid, Transform3D(Basis(), offset))


# The triangles of the cells from (x0, z0) to (x1, z1), split as a heightmap's are and wound to face up,
# without those touching a hole. They collide on both sides, as a heightmap's do.
func _add_mesh(heights: PackedFloat32Array, holes: PackedByteArray, width: int, x0: int, x1: int, z0: int, z1: int, offset: Vector3) -> void:
	var middle := Vector3((x0 + x1) * 0.5, 0.0, (z0 + z1) * 0.5)
	var at := func(x: int, z: int) -> Vector3:
		return Vector3(x, heights[z * width + x], z) - middle
	var faces := PackedVector3Array()
	for z in range(z0, z1):
		for x in range(x0, x1):
			var a := z * width + x
			var b := a + 1
			var c := a + width
			var d := c + 1
			if holes[a] == 0 and holes[b] == 0 and holes[c] == 0:
				faces.append(at.call(x, z))
				faces.append(at.call(x + 1, z))
				faces.append(at.call(x, z + 1))
			if holes[b] == 0 and holes[d] == 0 and holes[c] == 0:
				faces.append(at.call(x + 1, z))
				faces.append(at.call(x + 1, z + 1))
				faces.append(at.call(x, z + 1))
	var shape_rid := PhysicsServer3D.concave_polygon_shape_create()
	PhysicsServer3D.shape_set_data(shape_rid, {"faces": faces, "backface_collision": true})
	_shape_rids.append(shape_rid)
	PhysicsServer3D.body_add_shape(_body_rid, shape_rid, Transform3D(Basis(), offset))


func _update_transform() -> void:
	if _terrain_data == null:
		_logger.debug("HTerrainCollider: terrain data not set yet")
		return

#	if aabb == null:
#		aabb = _terrain_data.get_aabb()

	var width := _terrain_data.get_resolution()
	var depth := _terrain_data.get_resolution()
	#var height = aabb.size.y

	#_terrain_transform

	var trans := Transform3D(Basis(), 0.5 * Vector3(width - 1, 0, depth - 1))
	
	# And then apply the terrain transform
	trans = _terrain_transform * trans

	PhysicsServer3D.body_set_state(_body_rid, PhysicsServer3D.BODY_STATE_TRANSFORM, trans)
	# Cannot use shape transform when scaling is involved,
	# because Godot is undoing that scale for some reason.
	# See https://github.com/Zylann/godot_heightmap_plugin/issues/70
	#PhysicsServer.body_set_shape_transform(_body_rid, 0, trans)
