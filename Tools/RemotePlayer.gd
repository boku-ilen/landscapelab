extends AbstractPlayer
class_name RemotePlayer
func set_look_direction(dir: Vector2):
	$Camera3D.global_rotation = Vector3(dir.x, dir.y,0)
