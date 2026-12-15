extends Node
class_name RemoteRenderManager

const SERVER_PORT := 4242
var _tcp_server := TCPServer.new()
var _ws_peers: Array[WebSocketPeer] = []

@export var camera_controller: RemotePlayer
@export var layer_renderers_manager: LayerCompositionRenderers
@export var viewport: SubViewport
@export var position_manager: PositionManager

class ImageRequest:
	var location: Vector2
	var heading: Vector2
	var serial_id: int
	var peer: WebSocketPeer
	var resolution: Vector2i
	var processing_stage: RenderProcessingStage = RenderProcessingStage.Teleport
	var capture: Image = null
	var fov: float = 90.0
	func _init(image_location: Vector2, camera_heading: Vector2, id: int, requesting_peer: WebSocketPeer, image_dimensions: Vector2i, cam_fov = 90.0) -> void:
		location = image_location
		heading = camera_heading
		serial_id = id
		peer = requesting_peer
		resolution = image_dimensions
		fov = cam_fov
		
	func _to_string() -> String:
		return "Request: photo with id " + str(serial_id) + " at " + str(location) + ", heading " + str(heading)

enum RenderProcessingStage{
	Teleport,
	RenderWait,
	Done
}

var request_queue: Array[ImageRequest] = []
var current_request: ImageRequest = null
var processing_stage: RenderProcessingStage

func capture_and_disconnect():
	for i in range(10):
		camera_controller.teleport(position_manager.to_engine_coordinates(Vector3(current_request.location.x + randf_range(-5, 5), 0, current_request.location.y + randf_range(-5,5))))
		await RenderingServer.frame_post_draw
	camera_controller.teleport(position_manager.to_engine_coordinates(Vector3(current_request.location.x, 0, current_request.location.y)))
	await RenderingServer.frame_post_draw
	logger.info("Captured requested frame")
	current_request.capture = viewport.get_texture().get_image()
	current_request.processing_stage = RenderProcessingStage.Done
	layer_renderers_manager.loading_finished.disconnect(capture_and_disconnect)

# screenshotting state machine
func step_process():
	if !current_request:
		return
	if current_request.processing_stage == RenderProcessingStage.Teleport:
		# perform teleport to requested location
		camera_controller.position = position_manager.to_engine_coordinates(Vector3(current_request.location.x, 1000, current_request.location.y))
		camera_controller.place_onto_ground(false)
		viewport.size = current_request.resolution
		# perform camera rotate to requested heading
		camera_controller.set_look_direction(current_request.heading)
		camera_controller.set_fov(current_request.fov)
		current_request.processing_stage = RenderProcessingStage.RenderWait
		# check if all renderers are done, take screenshot and advance stage if yes
		if !layer_renderers_manager.loading_finished.is_connected(capture_and_disconnect):
			layer_renderers_manager.loading_finished.connect(capture_and_disconnect)
		layer_renderers_manager.apply_center(position_manager.get_center())
		
		
	
		
	elif current_request.processing_stage == RenderProcessingStage.Done:
		# screenshot is taken, send it to the requesting peer
		current_request.peer.send(current_request.capture.save_png_to_buffer())
		current_request = null
		

# JSON request format:
# {
# "location" : { "lat":12.345, "lon": 12.345 },
# "heading" : { "yaw": 123.45, "pitch": 123.45},
# "id" : 123
# }
func _ready() -> void:
	# start TCP server to listen for Websocket connections
	var server_status := _tcp_server.listen(SERVER_PORT)
	if server_status == OK:
		logger.info("TCP/WS Server listening on *:" + str(SERVER_PORT))
	else:
		logger.error("TCP Server failed to start with error code " + str(server_status))
		set_process(false)


func _process(delta: float) -> void:
	while _tcp_server.is_connection_available():
		var peer = WebSocketPeer.new()
		peer.outbound_buffer_size = 1024*1024*8
		peer.accept_stream(_tcp_server.take_connection())
		_ws_peers.append(peer)
	
	for peer in _ws_peers:
		peer.poll()
		var state := peer.get_ready_state()
		if state == WebSocketPeer.STATE_OPEN:
			# process all pending packets from this peer
			while peer.get_available_packet_count():
				var packet := peer.get_packet()
				var packet_text := packet.get_string_from_utf8()
				var packet_obj: Dictionary = JSON.parse_string(packet_text)
				if packet_obj == null:
					logger.warn("received invalid JSON from WebSocket peer! Text was " % packet_text)
					continue
				var location := Vector2(packet_obj["location"]["x"], packet_obj["location"]["y"])
				var heading := Vector2(packet_obj["heading"]["pitch"], packet_obj["heading"]["yaw"])
				var id = packet_obj["id"]
				var resolution := Vector2i(packet_obj["resolution"][0], packet_obj["resolution"][1])
				var req_fov = 90
				if "fov" in packet_obj.keys():
					req_fov = packet_obj["fov"]
				request_queue.append(ImageRequest.new(location, heading, id, peer, resolution, req_fov))
	# remove all dead connections
	_ws_peers = _ws_peers.filter(
			func (peer): return peer.get_ready_state() != WebSocketPeer.STATE_CLOSED
	)
	
	if current_request == null and request_queue:
		current_request = request_queue.pop_front()
	
	if current_request:
		step_process()