extends Node3D
class_name BuildingFactory


const hinge_material: ShaderMaterial = preload("res://addons/modular_buildings/Material/hinge_corner.tres")
const billboard_template: PackedScene = preload("res://addons/modular_buildings/BuildingBillboardBase.tscn")
const simple_mesh_material: ShaderMaterial = preload("res://addons/modular_buildings/Material/SimpleBuildingMat.tres")

# How much the building blocks may be scaled before using spacers
const MIN_SCALE := 0.9
const MAX_SCALE := 1.1
# How much deviation from 90 deg is allowed before using hinge-corner
const TOLERATE_90_DEG_DEVIATION = 0.01

static var mesh_plus_material_cache = {}

enum BuildingDetail {
	Full,
	SimpleMesh,
	Billboard,
	None
}

## Build a building from metadata, logic, data sources and materials
static func build_building(building_root: Node3D, metadata: ModularBuildingMetadata, node_graphs_by_floor: Array[BuildingGraphRunner.RunnableNode] = [], sources: Dictionary[String, NodeDataSource] = {}, materials_by_name: Dictionary[String, Material] = {}, geo_feature = null, level_of_detail: BuildingDetail = BuildingDetail.Full) -> Node3D:
	if sources == {}:
		# placeholder values
		sources = {
			"prev_module_id": FixedInputDataSource.new("prev_id"),
			"below_module_id": FixedInputDataSource.new("low_id"),
			"edge_dist": FixedInputDataSource.new(4.2),
			"edge_length": FixedInputDataSource.new(99999.3),
			"edge_normal": FixedInputDataSource.new(Vector3(1,0,1)),
			"is_most_distant_edge": FixedInputDataSource.new(false),
			"floor_num": FixedInputDataSource.new(2.0),
			"floor_amount": FixedInputDataSource.new(5.0),
			"all_module_ids": FixedInputDataSource.new(["mod_a", "mod_b", "mod_c"]), 
			"rand": DynamicInputDataSource.new(func (): return randf()),
			"geo_feature": FixedInputDataSource.new(MockGeoFeature.new())
		}
	if not geo_feature == null:
		sources["geo_feature"] = FixedInputDataSource.new(geo_feature)
	
	if level_of_detail == BuildingDetail.SimpleMesh:
		return _build_simplified_mesh(building_root, metadata, materials_by_name, geo_feature)
	if level_of_detail == BuildingDetail.Billboard:
		return _build_billboard_object(building_root, metadata, materials_by_name)
	
	return _build_full_mesh(building_root,metadata,node_graphs_by_floor,sources, materials_by_name, geo_feature)
	

static func _build_full_mesh(building_root: Node3D, metadata:ModularBuildingMetadata, node_graphs_by_floor: Array[BuildingGraphRunner.RunnableNode] = [], sources: Dictionary[String, NodeDataSource] = {}, materials_by_name: Dictionary[String, Material] = {}, geo_feature = null):
	var rng = RandomNumberGenerator.new()
	rng.seed = geo_feature.get_id()
	
	var edges: Array[Edge] = _footprint_to_edges(metadata.footprint)
	building_root.position = metadata.position
	if edges.is_empty():
		print("no edges")
		return building_root
	
	var module_indices := []
	for edge in edges:
		module_indices.append({})
	var overall_floor_height := 0.
	
	# Get some most extreme edges to pass to the graph later
	var most_distant_edge = edges[0]
	var most_distant_edge_distance = INF
	for edge in edges:
		var distance_here = ((edge.p1 - edge.p0) / 2.0).length()
		# FIXME: Hardcoded requirement for most distant edge to be 6.0 or larger, this should be avoided
		if (edge.length > 6.0) and (distance_here < most_distant_edge_distance):
			most_distant_edge_distance = distance_here
			most_distant_edge = edge
	
	var corner_infos = _compute_corner_infos(edges)

	# create mapping of all meshes used to MultiMeshInstances that represent all instances within the building
	var mesh_multi_map = {}
	var all_meshes = []
	for floor_def in metadata.floor_definitions:
		for wall_def in floor_def.walls:
			all_meshes.append(wall_def.model)
			if wall_def.alternate_model != null:
				all_meshes.append(wall_def.alternate_model)
		all_meshes.append(floor_def.spacer_block)
		all_meshes.append(floor_def.corner_90)
	
	for mesh: Mesh in all_meshes:
		if mesh in mesh_multi_map.keys():
			# skip already known meshes (e.g. for repeated layer definitions)
			continue
		mesh_multi_map[mesh] = MultiMeshInstance3D.new()
		var multi_mesh := MultiMesh.new()
		multi_mesh.transform_format = MultiMesh.TRANSFORM_3D
		
		var combined_material_path = str(mesh.get_rid())
		for surf_i in mesh.get_surface_count():
			var surf_name = mesh.surface_get_name(surf_i)
			if surf_name in materials_by_name and materials_by_name[surf_name]:
				combined_material_path += str(materials_by_name[surf_name].get_rid())
		
		if not combined_material_path in mesh_plus_material_cache.keys():
			multi_mesh.mesh = mesh.duplicate()
			mesh_plus_material_cache[combined_material_path] = multi_mesh.mesh
		else:
			multi_mesh.mesh = mesh_plus_material_cache[combined_material_path]
		
		for surf_i in multi_mesh.mesh.get_surface_count():
			if not multi_mesh.mesh is ArrayMesh:
				continue
			var array_mesh := multi_mesh.mesh as ArrayMesh
			var surf_name = array_mesh.surface_get_name(surf_i)
			if surf_name in materials_by_name:
				array_mesh.surface_set_material(surf_i, materials_by_name[surf_name])
		# needs to be true so we can set instance parameters (angle,..) 
		multi_mesh.use_custom_data = true
		# assumption: 2000 instances is enough for any single component mesh -> more instances means more memory!
		multi_mesh.instance_count = 2000
		multi_mesh.visible_instance_count = 0
		mesh_multi_map[mesh].multimesh = multi_mesh
		building_root.add_child.call_deferred(mesh_multi_map[mesh])
	
	var temp_height = 0
	var temp_floor = 0
	while temp_height < metadata.building_height:
		temp_height += metadata.floor_definitions[min(temp_floor, len(metadata.floor_definitions) - 1)].height
		temp_floor += 1
	sources["floor_amount"].held_data = temp_floor

	
	# Iterate floors and edges
	var floor_num = 0
	while overall_floor_height < metadata.building_height:		
		# Meta
		
		var floor_assets = metadata.floor_definitions[min(floor_num, len(metadata.floor_definitions) - 1)]
		var floor_height = floor_assets.height
		var floor_rules: JSON = floor_assets.selection_rules
		var node_types: JSON = preload("res://addons/building_graph_editor/BuildingGraphSystem/node_types.json")
		#print(floor_rules)
		sources["all_module_ids"].held_data = floor_assets.walls.map(func (def: WallTileDefinition): return def.facade_feature_id)

		var node_graph: BuildingGraphRunner.RunnableNode
		if node_graphs_by_floor:
			node_graph = node_graphs_by_floor[min(floor_num, len(metadata.floor_definitions) - 1)]
		else:
			node_graph = BuildingGraphRunner.setup_executable_graph(floor_rules.data, node_types.data, sources)
		var node_graph_cache := {}
		
		var corner_mesh = mesh_multi_map[floor_assets.corner_90].multimesh
		
		# map point-specified special features to the what edges are affected
		var point_edge_mapping = {}
		for feature_id in metadata.feature_positions:
			point_edge_mapping[feature_id] = []
			for point in metadata.feature_positions[feature_id]:
				var distances = []
				for i in edges.size():
					# get closest in-segment point
					var closest_p = Geometry2D.get_closest_point_to_segment(point, edges[i].p0, edges[i].p1)
					distances.append([i, (point - closest_p).length(), closest_p])
				# store which edge passes the closest
				distances.sort_custom(func (l1, l2): return l1[1] < l2[1])
				point_edge_mapping[feature_id].append([distances[0][0], distances[0][2]])
		sources["floor_num"].held_data = floor_num
		# Create the corner pieces, the edges will be updated according to they
		# mesh extent (to guarantee no overlap)
		for i in edges.size():
			var edge_current = _populate_corner(
				edges[i], 
				corner_mesh, 
				corner_infos[i],
				overall_floor_height)
			
			# Populate the edges with modules
			
			# for the special feature points belonging to this edge, we pass their on-segment points 
			var points_on_edge: Dictionary[String, Array] = {}
			for k in metadata.feature_positions:
				points_on_edge.set(k, [])
				for point_i in metadata.feature_positions[k].size():
					if point_edge_mapping[k][point_i][0] == i:
						points_on_edge[k].append(point_edge_mapping[k][point_i][1])
			
			# To ensure a uniform distribution along the floors, we also store the chosen modules
			module_indices[i] = _compute_edges(
				edge_current.p0,
				edge_current.p1, 
				overall_floor_height,
				floor_assets.walls, 
				floor_assets.spacer_block,
				module_indices[i],
				mesh_multi_map,
				points_on_edge,
				node_graph, 
				node_graph_cache,
				sources,
				edges[i] == most_distant_edge,
				rng)
			node_graph.prune_cache_by_class(node_graph_cache, BuildingGraphRunner.NodeCacheClass.EdgeStatic)
		
		overall_floor_height += floor_height
		floor_num += 1

		node_graph.prune_cache_by_class(node_graph_cache, BuildingGraphRunner.NodeCacheClass.FloorStatic)
		# repeat until we've reached or exceeded the knwon height of the building
		if overall_floor_height >= metadata.building_height:
			break
	return building_root

# build a simplified variant of the building without modules or graph execution
static func _build_simplified_mesh(building_root: Node3D, metadata: ModularBuildingMetadata, materials_by_name: Dictionary[String, Material] = {}, geo_feature = null):
	var footprint_verts := metadata.footprint
	if not Geometry2D.is_polygon_clockwise(footprint_verts):
		footprint_verts.reverse()
	var height := 0.0
	var checked_floor = 0
	
	while height < metadata.building_height:
		height += metadata.floor_definitions[max(checked_floor, len(metadata.floor_definitions) - 1)].height
	
	var surf_tool = SurfaceTool.new()
	surf_tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	
	for vert_i in len(footprint_verts):
		var bottom_start := Vector3(footprint_verts[vert_i].x, 0, footprint_verts[vert_i].y)
		var bottom_end := Vector3(footprint_verts[(vert_i + 1) % len(footprint_verts)].x, 0, footprint_verts[(vert_i + 1) % len(footprint_verts)].y)
		var top_start := bottom_start + Vector3(0,height,0)
		var top_end := bottom_end + Vector3(0,height,0)
		
		var edge_direction := (bottom_end - bottom_start).normalized()
		var normal_direction := -(Vector3.UP.cross(edge_direction).normalized())
		
		var tri_verts := [bottom_start, top_start, bottom_end, top_start, top_end, bottom_end]
		var uvs := [Vector2(0,0), Vector2(0,1), Vector2(1,1), Vector2(0,1), Vector2(1,1), Vector2(1,0)]
		for tri_vert_i in len(tri_verts):
			surf_tool.set_uv(uvs[tri_vert_i])
			surf_tool.set_normal(normal_direction)
			surf_tool.add_vertex(tri_verts[tri_vert_i])
	
	var generated_mesh := surf_tool.commit()
	
	# quick "roof": triangulated footprint
	var roof_arrays = []
	roof_arrays.resize(generated_mesh.ARRAY_MAX)
	
	var triangulated_footprint := Geometry2D.triangulate_polygon(footprint_verts)
	if len(triangulated_footprint) > 0:
		# we only construct the triangulated roof if triangulate_polygon returns a valid array
		var roof_tris: PackedVector3Array
		var roof_normals: PackedVector3Array
		for vert_ref in triangulated_footprint:
			var tri_vert = footprint_verts[vert_ref]
			roof_tris.push_back(Vector3(tri_vert.x, height, tri_vert.y))
			roof_normals.push_back(Vector3(0,1,0))
		roof_arrays[generated_mesh.ARRAY_VERTEX] = roof_tris
		roof_arrays[generated_mesh.ARRAY_NORMAL] = roof_normals
		# UVs are not currently necessary since the roof is untextured
		
		generated_mesh.add_surface_from_arrays(generated_mesh.PRIMITIVE_TRIANGLES, roof_arrays)
	#generated_mesh.regen_normal_maps()
	generated_mesh.surface_set_material(0, simple_mesh_material)#materials_by_name["Wall_Primary"])
	
	var mesh_instance := MeshInstance3D.new()
	mesh_instance.mesh = generated_mesh
	if materials_by_name.has("Wall_Primary"):
		mesh_instance.set_instance_shader_parameter("albedo_tint", (materials_by_name["Wall_Primary"] as ShaderMaterial).get_shader_parameter("base_albedo_tint"))
	else:
		mesh_instance.set_instance_shader_parameter("albedo_tint", Color.WHITE_SMOKE)
	building_root.add_child.call_deferred(mesh_instance)
	return building_root

# create and configure a y-billboard matching building dimensions and color approximately
static func _build_billboard_object(root_node: Node3D, metadata: ModularBuildingMetadata, materials_by_name: Dictionary[String, Material] = {}):
	var billboard_instance := billboard_template.instantiate() as BuildingBillboard

	var height := 0.0
	var num_floor = 0
	
	# determine proper number of floors to tile to
	while height < metadata.building_height:
		height += metadata.floor_definitions[min(num_floor, len(metadata.floor_definitions) - 1)].height
		num_floor += 1
		
	# determine polygon extent to pass to billboard for interpolated scaling
	var polygon_max = metadata.footprint[0]
	var polygon_min = metadata.footprint[0]
	for poly_vert in metadata.footprint:
		polygon_max.x = max(polygon_max.x, poly_vert.x)
		polygon_max.y = max(polygon_max.y, poly_vert.y)
		polygon_min.x = min(polygon_min.x, poly_vert.x)
		polygon_min.y = min(polygon_min.y, poly_vert.y)
	var polygon_extent = polygon_max - polygon_min
	
	
	# get billboard tint from primary wall tint
	var tint_color := Color.WHITE
	#print(materials_by_name.keys())
	if materials_by_name.has("Wall_Primary"):
		tint_color = (materials_by_name["Wall_Primary"] as ShaderMaterial).get_shader_parameter("base_albedo_tint")
		

	root_node.add_child.call_deferred(billboard_instance)
	billboard_instance.construct(num_floor, 
			polygon_extent,
			tint_color)
	
	return root_node
# Returns the new edge with regard to the corner
static func _populate_corner(
	edge_i: Edge,
	corner_mesh: MultiMesh, 
	corner_info_i: Dictionary,
	overall_floor_height: float) -> Edge:
	# Create a hinge corner asset from the mesh
	var next_instance_index = corner_mesh.visible_instance_count
	corner_mesh.visible_instance_count += 1
	
	
	# Cached asset extents
	var asset_extent = ModuleSpecs.get_module_spec(corner_mesh.mesh).asset_extent
	
	# Create a new edge that respects the extent of the corner asset
	var subtrahend_0 = edge_i.dir * asset_extent.x 
	var subtrahend_1 = edge_i.dir * asset_extent.y
	

	var corner_transform = Transform3D()\
		.translated(corner_info_i["position"])\
		.looking_at(corner_info_i.position + Vector3(corner_info_i.direction.x, 0, corner_info_i.direction.y) * 5)\
		.translated(Vector3.UP * overall_floor_height)#\

	corner_mesh.set_instance_transform(next_instance_index, corner_transform)
	corner_mesh.set_instance_custom_data(next_instance_index, Color(corner_info_i["angle"], 0, 0, 0))
	
	return Edge.new(edge_i.p0 + subtrahend_0, edge_i.p1 - subtrahend_1)

# Calculate the mean (middle) angle between two angles in radians.
static func _mean_angle(alpha: float, beta: float)-> float:
	var smallest = min(alpha, beta) + PI
	var largest = max(alpha, beta) + PI
	var result = smallest + (largest - smallest) / 2
	# special case: distance via the wrap point 2*PI+x === 0+x smaller than straight distance
	# theoretically ambiguous at exactly largest-smallest = PI
	if 2*PI - largest + smallest < largest - smallest and not largest - smallest - PI < 0.0001:
		result = smallest - (2*PI - largest + smallest) / 2
	return result - PI

static func _compute_corner_infos(edges: Array[Edge]) -> Array[Dictionary]:
	var corner_infos: Array[Dictionary] = []
	corner_infos.resize(edges.size())
	for i in edges.size():
		# Set dict
		corner_infos[i] = {}
		
		# Determine the angle to the next edge 
		var edge_current: Edge = edges[i]
		var edge_next: Edge = edges[(i+1) % edges.size()]

		corner_infos[i]["angle"] = (edge_current.dir).angle_to(edge_next.dir)
		
		# Correct transformation (position and rotation)
		var corner_position = edge_current.p1
		corner_infos[i]["position"] = Vector3(corner_position.x, 0, corner_position.y)
		
		corner_infos[i]["direction"] = Vector2.from_angle(_mean_angle(edge_current.dir.angle(), edge_next.dir.angle()))
		
	return corner_infos


## Add a single module to the given multimesh
static func _instance_module(multi_mesh: MultiMesh, module_width: float, scale_x: float,
		p1: Vector2, dir: Vector2, cursor: float, overall_floor_height: float, edge_vec: Vector2, index: int) -> void:
	
	var new_instance_id = multi_mesh.visible_instance_count
	multi_mesh.visible_instance_count += 1

	# Position centre‑line of segment along edge
	var off: Vector2 = dir * (cursor + module_width * scale_x * 0.5)
	
	# Aim outward (perpendicular to edge)
	var look_dir = Vector3(edge_vec.x, overall_floor_height, edge_vec.y).cross(Vector3.UP)
	var instance_transform = Transform3D()\
		.translated(Vector3(p1.x + off.x, overall_floor_height, p1.y + off.y))\
		.looking_at(look_dir + Vector3(p1.x + off.x, overall_floor_height, p1.y + off.y))
	
	multi_mesh.set_instance_transform(
		new_instance_id, 
		instance_transform
	)

# ------------------------------------------------
# _populate_edge with balanced spacers
# ------------------------------------------------
static func _compute_edges(p1: Vector2, p2: Vector2,
		overall_floor_height: float, floor_assets: Array[WallTileDefinition],
		spacer_block: Mesh, module_indices: Dictionary, multi_mesh_map: Dictionary,
		feature_offsets: Dictionary[String, Array], executable_graph: BuildingGraphRunner.RunnableNode,
		executable_graph_cache: Dictionary,source_dict: Dictionary[String, NodeDataSource],
		is_most_distant: bool, rng: RandomNumberGenerator) -> Dictionary:
	var edge_vec: Vector2 = p2 - p1
	var edge_length: float = edge_vec.length()
	if edge_length < 0.01:
		print("edge short")
		return module_indices
	var dir: Vector2 = edge_vec.normalized()

	var spacer_width: float = spacer_block.get_aabb().size.x

	# ------------------------
	# 1) Choose main modules   
	# ------------------------
	# We need to store the modules until we know how many of them can fit
	var modules: Array = []
	
	var current_block_index := 0
	
	# Store how much width we processed altogether until now
	var used_width := 0.0
	var assumed_model_width = 2.0
	var populable_edge_length = floor(edge_length / assumed_model_width) * assumed_model_width
	var use_fillers := false
	var spacers := {"left": [], "right": [], "scale": 1.}
	var module_scale := 1.0
	var last_module_index = -1
	while not floor_assets.is_empty():
		var valid_found = false
		
		# populate module-scope data sources
		if last_module_index >= 0:
			source_dict["prev_module_id"].held_data = floor_assets[last_module_index].facade_feature_id
		else:
			source_dict["prev_module_id"].held_data = ""
		
		if len(modules) in module_indices.keys():
			source_dict["below_module_id"].held_data = module_indices[len(modules)].facade_feature_id
		else:
			source_dict["below_module_id"].held_data = ""
		
		source_dict["edge_dist"].held_data = min(populable_edge_length - (used_width + assumed_model_width / 2), used_width + assumed_model_width / 2)
		source_dict["edge_length"].held_data = populable_edge_length
		source_dict["is_most_distant_edge"].held_data = is_most_distant
		
		var normal = Vector2.from_angle(dir.angle() - PI/2)
		source_dict["edge_normal"].held_data = Vector3(normal.x, 0, normal.y)
		
		# run decision graph
		var next_id: String = str(executable_graph.get_slot_input(0, executable_graph_cache))

		var candidates = floor_assets.filter(func (wtd: WallTileDefinition): return wtd.facade_feature_id == next_id)
		
		# use graph-chosen module, otherwise pick randomly
		var actual_id = rng.randi_range(0,floor_assets.size() - 1)
		if candidates.size() > 0:
			actual_id = floor_assets.find(candidates[0])

		last_module_index = actual_id
		var next_module_index = actual_id
		
		# prune cache
		executable_graph.prune_cache_by_class(executable_graph_cache, BuildingGraphRunner.NodeCacheClass.ModuleStatic)
		
		var mesh: Mesh = floor_assets[next_module_index].model
		
		var module_width := mesh.get_aabb().size.x
		
		# Module is overriden if we need a feature specified by geodata point at this spot
		var potential_positioned_features = floor_assets.filter(func (w): return w.facade_feature_id in feature_offsets.keys())
		if len(potential_positioned_features) > 0:
			#print("ppf")
			# candidate for placement, check if close enough
			var candidate_mesh: Mesh = potential_positioned_features[0].model
			var candidate_width = candidate_mesh.get_aabb().size.x

			if feature_offsets[potential_positioned_features[0].facade_feature_id].any(func (off): return (off - (p1 + ((p2-p1).normalized()) * (used_width + candidate_width / 2))).length() < candidate_width / 2):
				mesh = candidate_mesh
				last_module_index = floor_assets.find(potential_positioned_features[0])
				module_width = candidate_width
		
		if floor_assets[last_module_index].alternate_model != null:
			if rng.randf() < floor_assets[last_module_index].probability:
				mesh = floor_assets[last_module_index].alternate_model
		
		# save chosen module for future layers
		module_indices[len(modules)] = floor_assets[last_module_index]

		if used_width + module_width > edge_length:
			break
			
		modules.append({"mesh": mesh, "width": module_width})
		used_width += module_width
		current_block_index += 1

	if use_fillers:
		spacers = _get_spacers(edge_length, used_width, spacer_width)

	# ------------------------
	# 2) Instantiate modules   
	# ------------------------
	var cursor := 0.0

	# 2a) Leading spacer
	var spacer_stretch_factor = (edge_length - used_width) / spacer_width * 0.5
	var spacer_current_index = multi_mesh_map[spacer_block].multimesh.visible_instance_count
	multi_mesh_map[spacer_block].multimesh.visible_instance_count += 2
	var look_dir = Vector3(edge_vec.x, overall_floor_height, edge_vec.y).cross(Vector3.UP)
	var spacer_current_offset: Vector2 = dir * (cursor + (edge_length - used_width) * 0.25)
	cursor += (edge_length - used_width) * 0.5

	multi_mesh_map[spacer_block].multimesh.set_instance_transform(spacer_current_index, Transform3D()\
		.translated(Vector3(p1.x + spacer_current_offset.x, overall_floor_height, p1.y + spacer_current_offset.y))\
		.looking_at(look_dir + Vector3(p1.x + spacer_current_offset.x, overall_floor_height, p1.y + spacer_current_offset.y)))
	
	# spacer width controlled by shader via instance data
	multi_mesh_map[spacer_block].multimesh.set_instance_custom_data(spacer_current_index, Color(spacer_stretch_factor, 0.0,0.0,0.0))

	# 2b) Main building modules
	var index := 0
	for m in modules:
		_instance_module(multi_mesh_map[m["mesh"]].multimesh, m["width"], module_scale,
			p1, dir, cursor, overall_floor_height, edge_vec, index)
		cursor += m.width * module_scale
		index += 1
	
	# 2c) ending spacer
	spacer_current_offset = dir * (cursor + (edge_length - used_width) * 0.25)
	cursor += (edge_length - used_width) * 0.5
	spacer_current_index += 1
	multi_mesh_map[spacer_block].multimesh.set_instance_transform(spacer_current_index, Transform3D()\
		.translated(Vector3(p1.x + spacer_current_offset.x, overall_floor_height, p1.y + spacer_current_offset.y))\
		.looking_at(look_dir + Vector3(p1.x + spacer_current_offset.x, overall_floor_height, p1.y + spacer_current_offset.y)))
	multi_mesh_map[spacer_block].multimesh.set_instance_custom_data(spacer_current_index, Color(spacer_stretch_factor, 0.0,0.0,0.0))
	return module_indices


static func _get_spacers(edge_length: float, used_width: float, spacer_width: float):
	assert(spacer_width != 0.0, "Not a valid spacer-element")
	
	# with dynamically sized spacers, each side takes half the remaining space
	var remaining_edge = max(edge_length - used_width, 0.0)

	return {"left": remaining_edge / spacer_width * 0.5, "right": remaining_edge / spacer_width * 0.5, "scale": 1}


static func _footprint_to_edges(footprint: Array[Vector2]) -> Array[Edge]:
	if Geometry2D.is_polygon_clockwise(footprint): 
		footprint.reverse()
	
	if footprint.size() < 3:
		push_error("Footprint must have at least 3 vertices")
		return []
	
	# Create edge list
	var edges: Array[Edge] = []
	for i in range(footprint.size()):
		edges.push_back(Edge.new(footprint[i], footprint[(i+1) % footprint.size()]))
	
	return edges
