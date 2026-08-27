package peote.server;

import haxe.io.Bytes;

// One entry of a user's "in_joints": a joint this user has ENTERED (is a member of).
typedef InJoint = {
	userIdOwn:Int, // id of the joint owner
	jointNrOwn:Int, // the owner's own joint number
	userNrIn:Int // this member's slot number inside the joint
};

// One entry of a joint's "users_in": a member connected to the joint.
typedef UserIn = {
	userIdIn:Int, // id of the member
	jointNrIn:Int // the member's own in_joint number
};

// Per logged-in user state.
typedef JointUser = {
	inJoints:Map<Int, InJoint>, // joint_nr_IN  -> InJoint   (joints this user entered)
	joints:Map<Int, String> // joint_nr_OWN -> joint key  (joints this user owns)
};

// A joint (open channel).
typedef Joint = {
	nr:Int, // owner's joint number
	owner:Int, // owner user id
	hidden:Bool, // excluded from the public portal list
	name:Bytes, // original joint id bytes (for getPortalList)
	usersIn:Map<Int, UserIn> // user_nr_IN -> UserIn (members connected here)
};

typedef ToJointResult = {userIdOwn:Int, jointNrOwn:Int, userNrIn:Int};
typedef FromJointResult = {userIdIn:Int, jointNrIn:Int};
typedef ConnectResult = {userNr:Int, jointNrIn:Int, ownerId:Int, ownerNr:Int};
typedef DisconnectResult = {userIdOwn:Int, jointNrOwn:Int, userNrIn:Int};
typedef DisconnectedMember = {recipient:Int, jointNr:Int};
typedef DisconnectedOwner = {recipient:Int, jointNrOwn:Int, userNr:Int};
typedef DeleteUserResult = {listIn:Array<DisconnectedMember>, listOwn:Array<DisconnectedOwner>};

/**
	The joint routing model — a faithful port of `Peote/Joints.pm`.

	Two global tables, exactly as the Perl:
	  - `users`  : user id  -> { in_joints, joints }
	  - `joints` : joint key -> { nr, owner, users_in }

	Joint ids are arbitrary bytes coming off the wire, so they are keyed here by
	their hex encoding (an injective, ASCII-safe map key); the original bytes are
	kept on the joint for the portal listing.

	Limits are the same as the original: up to 128 joints (owned or entered) per
	user and up to 256 members per joint.
*/
class Joints {
	var config:Config;
	var logger:Logger;

	var users:Map<Int, JointUser> = new Map();
	var joints:Map<String, Joint> = new Map();

	public function new(config:Config, logger:Logger) {
		this.config = config;
		this.logger = logger;
	}

	static inline function keyOf(jointId:Bytes):String {
		return jointId.toHex();
	}

	// Lowest free key in [min, max] for a map, or -1 when the range is full.
	// (Port of getKeyByInsert, but without inserting — callers insert on success.)
	static function findFreeKey<T>(m:Map<Int, T>, min:Int, max:Int):Int {
		var nr = min;
		while (m.exists(nr) && nr <= max)
			nr++;
		return (nr <= max) ? nr : -1;
	}

	public function addUser(userId:Int):Void {
		if (!users.exists(userId)) {
			users.set(userId, {inJoints: new Map(), joints: new Map()});
		}
	}

	// (user_id_OWN, joint_nr_OWN, user_nr_IN) for one of this user's entered joints,
	// or (-1,-1,-1) if there is no in_joint with that number.
	public function toJoint(userId:Int, jointNr:Int):ToJointResult {
		var u = users.get(userId);
		if (u != null && u.inJoints.exists(jointNr)) {
			var ij = u.inJoints.get(jointNr);
			return {userIdOwn: ij.userIdOwn, jointNrOwn: ij.jointNrOwn, userNrIn: ij.userNrIn};
		}
		return {userIdOwn: -1, jointNrOwn: -1, userNrIn: -1};
	}

	// (user_id_IN, joint_nr_IN) for a member of one of this user's OWNED joints.
	// (-1,-1) if no such member number; (-2,-2) if the user does not own that joint.
	public function fromJoint(userId:Int, jointNr:Int, recieverNr:Int):FromJointResult {
		var u = users.get(userId);
		if (u != null && u.joints.exists(jointNr)) {
			var jointId = u.joints.get(jointNr);
			var j = joints.get(jointId);
			if (j != null && j.usersIn.exists(recieverNr)) {
				var ui = j.usersIn.get(recieverNr);
				return {userIdIn: ui.userIdIn, jointNrIn: ui.jointNrIn};
			}
			return {userIdIn: -1, jointNrIn: -1};
		}
		return {userIdIn: -2, jointNrIn: -2};
	}

	// All members of one of this user's OWNED joints (user_nr_IN -> UserIn), or null
	// if the user does not own that joint.
	public function fromJointBroadcast(userId:Int, jointNr:Int):Null<Map<Int, UserIn>> {
		var u = users.get(userId);
		if (u != null && u.joints.exists(jointNr)) {
			var j = joints.get(u.joints.get(jointNr));
			if (j != null) return j.usersIn;
		}
		return null;
	}

	// A JSON-ish list of visible joint names, e.g. "['room1','room2']".
	public function getPortalList():String {
		var message = "[";
		for (jointId in joints.keys()) {
			var j = joints.get(jointId);
			if (!j.hidden) {
				if (message != "[") message += ",";
				message += "'" + j.name.toString() + "'";
			}
		}
		message += "]";
		return message;
	}

	public function deleteUser(userId:Int):Null<DeleteUserResult> {
		var u = users.get(userId);
		if (u == null) return null; // user does not exist

		var listIn:Array<DisconnectedMember> = [];
		var listOwn:Array<DisconnectedOwner> = [];

		// For every joint this user OWNS: delete it, collecting the members kicked out.
		for (jointNrOwn in [for (k in u.joints.keys()) k]) {
			var sub = deleteJoint(userId, jointNrOwn);
			if (sub != null) for (e in sub) listIn.push(e);
		}
		// For every joint this user has ENTERED: disconnect, collecting the owners to notify.
		for (jointNrIn in [for (k in u.inJoints.keys()) k]) {
			var d = disconnect(userId, jointNrIn);
			if (d.userIdOwn > -1) {
				listOwn.push({recipient: d.userIdOwn, jointNrOwn: d.jointNrOwn, userNr: d.userNrIn});
			}
		}

		users.remove(userId);
		return {listIn: listIn, listOwn: listOwn};
	}

	public function deleteJoint(userId:Int, jointNrOwn:Int):Null<Array<DisconnectedMember>> {
		var u = users.get(userId);
		if (u == null || !u.joints.exists(jointNrOwn)) return null;
		var jointId = u.joints.get(jointNrOwn);

		var j = joints.get(jointId);
		if (j == null) return null; // joint does not exist

		var disconnectList:Array<DisconnectedMember> = [];

		// Disconnect every member connected to this joint.
		for (userNr in [for (k in j.usersIn.keys()) k]) {
			var ui = j.usersIn.get(userNr);
			var d = disconnect(ui.userIdIn, ui.jointNrIn);
			if (d.userIdOwn != -1) disconnectList.push({recipient: ui.userIdIn, jointNr: ui.jointNrIn});
		}

		// Remove the joint from its owner's owned list.
		var ownerUser = users.get(j.owner);
		if (ownerUser != null && ownerUser.joints.exists(j.nr)) {
			ownerUser.joints.remove(j.nr);
		}

		joints.remove(jointId);
		return disconnectList;
	}

	public function disconnect(userId:Int, jointNr:Int):DisconnectResult {
		var u = users.get(userId);
		if (u != null && u.inJoints.exists(jointNr)) {
			var ij = u.inJoints.get(jointNr);
			u.inJoints.remove(jointNr);

			var ownerUser = users.get(ij.userIdOwn);
			if (ownerUser != null && ownerUser.joints.exists(ij.jointNrOwn)) {
				var jointId = ownerUser.joints.get(ij.jointNrOwn);
				var j = joints.get(jointId);
				if (j != null && j.usersIn.exists(ij.userNrIn)) {
					j.usersIn.remove(ij.userNrIn);
				}
			}
			return {userIdOwn: ij.userIdOwn, jointNrOwn: ij.jointNrOwn, userNrIn: ij.userNrIn};
		}
		return {userIdOwn: -1, jointNrOwn: -1, userNrIn: -1};
	}

	// Returns the new joint number (0..127), -1 if the owner already holds 128 joints,
	// or -2 if a joint with this id already exists.
	public function create(userId:Int, jointId:Bytes):Int {
		var key = keyOf(jointId);
		if (!joints.exists(key)) {
			var u = users.get(userId);
			var jointNr = findFreeKey(u.joints, 0, 127);
			if (jointNr > -1) {
				u.joints.set(jointNr, key);
				joints.set(key, {nr: jointNr, owner: userId, hidden: false, name: jointId, usersIn: new Map()});
				return jointNr;
			}
			return -1; // full: an owner may hold at most 128 joints at once
		}
		return -2; // a joint with this id already exists
	}

	// On success: (user_nr_IN, joint_nr_IN, owner_id, owner_joint_nr).
	// Errors (all four fields carry the code):
	//   -1 no such joint, -2 joint is your own, -3 already in this joint,
	//   -4 joint full (256 members), -5 you already hold 128 in-joints.
	public function connect(userId:Int, jointId:Bytes):ConnectResult {
		var key = keyOf(jointId);
		var j = joints.get(key);
		if (j != null) {
			if (j.owner == userId) return err4(-2); // the joint is your own

			for (userNr in j.usersIn.keys()) {
				if (j.usersIn.get(userNr).userIdIn == userId) return err4(-3); // not twice in the same joint
			}

			var userNrIn = findFreeKey(j.usersIn, 0, 255);
			if (userNrIn > -1) {
				var u = users.get(userId);
				var jointNrIn = findFreeKey(u.inJoints, 0, 127);
				if (jointNrIn > -1) {
					j.usersIn.set(userNrIn, {userIdIn: userId, jointNrIn: jointNrIn});
					u.inJoints.set(jointNrIn, {userIdOwn: j.owner, jointNrOwn: j.nr, userNrIn: userNrIn});
					return {userNr: userNrIn, jointNrIn: jointNrIn, ownerId: j.owner, ownerNr: j.nr};
				}
				return err4(-5); // full: user already connected to 128 joints
			}
			return err4(-4); // full: more than 256 members already in this joint
		}
		return err4(-1); // no joint with this id
	}

	static inline function err4(code:Int):ConnectResult {
		return {userNr: code, jointNrIn: code, ownerId: code, ownerNr: code};
	}
}
