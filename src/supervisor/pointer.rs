//! A control stream owns one transient contact. Only the UI worker changes
//! ownership. Duplicate tickets are resolved before reaching that worker.
use super::*;

pub(super) struct Link {
    socket: UnixStream,
    active: AtomicBool,
}

pub(super) fn serve(
    access: &Access,
    socket: &UnixStream,
    input: &mut BufReader<Timed<&UnixStream>>,
    mut request: Request,
) -> Result<()> {
    let binding = request.binding();
    let link = Arc::new(Link {
        socket: socket.try_clone()?,
        active: AtomicBool::new(false),
    });
    let mut writer = Timed::private(socket)?;
    loop {
        let result = access.submit(request, Some(Arc::downgrade(&link)));
        let active = link.active.load(Ordering::Acquire);
        // This bit is for the private bridge only. Replaying a receipt on a
        // fresh stream does not keep it open or give it a live contact.
        let frame = match result {
            Ok(ok) => json!({"ok":ok,"pointer_active":active}),
            Err(error) => json!({"error":error.0,"pointer_active":active}),
        };
        writer.until(Some(Instant::now() + Duration::from_secs(2)));
        wire::write(&mut writer, &frame)?;
        if !active {
            return Ok(());
        }
        // Allow the native five-second timer to fire first. An abandoned
        // stream cannot occupy a worker indefinitely, even mid-frame.
        input
            .get_mut()
            .until(Some(Instant::now() + Duration::from_secs(6)));
        request = match wire::read(input, wire::REQUEST_LIMIT) {
            Err(Error("disconnected" | "deadline")) => return Ok(()),
            result => result?,
        };
        request.validate(true)?;
        if request.cmd != "pointer" || request.binding() != binding {
            return Err(Error("invalid_request"));
        }
    }
}

struct Contact {
    owner: Weak<Link>,
    public_id: String,
    native_id: String,
    began: u64,
    last: u64,
}

impl Contact {
    fn matches(&self, owner: &Weak<Link>, id: &str) -> bool {
        self.owner.ptr_eq(owner) && self.public_id == id
    }

    fn expired(&self, now: u64) -> bool {
        now >= self.last + 5_000 || now >= self.began + 60_000
    }
}

impl Drop for Contact {
    fn drop(&mut self) {
        if let Some(owner) = self.owner.upgrade() {
            owner.active.store(false, Ordering::Release);
        }
    }
}

#[derive(Default)]
pub(super) struct Contacts(Option<Contact>);

impl Contacts {
    pub(super) fn active(&self) -> bool {
        self.0.is_some()
    }

    pub(super) fn poll(&mut self, agent: &mut Agent, access: &Access) {
        if self.0.as_ref().is_some_and(|contact| {
            access.stop.load(Ordering::Acquire)
                || access.expired()
                || contact.expired(host::continuous())
                || contact
                    .owner
                    .upgrade()
                    .is_none_or(|link| !engine::peer_open(&link.socket))
        }) {
            self.cancel(agent, access);
        }
    }

    pub(super) fn cancel(&mut self, agent: &mut Agent, access: &Access) {
        if let Some(contact) = self.0.take() {
            cancel_native(agent, access, &contact.native_id);
        }
        access.pointer_active.store(false, Ordering::Release);
    }

    pub(super) fn call(
        &mut self,
        agent: &mut Agent,
        access: &Access,
        job: &Job,
        deadline: u64,
    ) -> Result<Value> {
        let req = &job.request;
        let owner = job.pointer.as_ref().ok_or(Error("invalid_request"))?;
        let link = owner
            .upgrade()
            .filter(|link| engine::peer_open(&link.socket))
            .ok_or(Error("canceled"))?;
        let phase = req.arg("phase")?;
        let id = req.arg("pointer_id")?;
        // Native ownership never uses the client's identifier. A delayed
        // cancellation cannot end another contact, even on public ID reuse.
        let native_id = if phase == "begin" {
            registry::random_id()
        } else {
            self.0
                .as_ref()
                .filter(|contact| contact.matches(owner, id))
                .ok_or(Error("invalid_request"))?
                .native_id
                .clone()
        };
        let mut args = req.args.clone();
        args["pointer_id"] = json!(native_id);
        access.pointer_active.store(true, Ordering::Release);
        let result = if access.stop.load(Ordering::Acquire) {
            Err(Error("canceled"))
        } else {
            agent.call("pointer", &args, &req.generation, deadline)
        };
        match (phase, &result) {
            ("begin", Ok(_)) => {
                // Native may have canceled the previous contact independently
                // on rotation, lifecycle change or loss of the target view.
                let now = host::continuous();
                self.0 = Some(Contact {
                    owner: owner.clone(),
                    public_id: id.into(),
                    native_id,
                    began: now,
                    last: now,
                });
                link.active.store(true, Ordering::Release);
            }
            ("move", Ok(_)) => {
                if let Some(contact) = &mut self.0 {
                    contact.last = host::continuous();
                }
            }
            (_, Ok(_)) => self.0 = None,
            (_, Err(Error("agent_exception" | "ui_stalled"))) => {
                cancel_native(agent, access, &native_id);
                if phase != "begin" {
                    self.0 = None;
                }
            }
            (
                _,
                Err(Error("invalid_request" | "stale_geometry" | "outside_surface" | "no_surface")),
            ) if phase != "begin" => self.0 = None,
            // A conflicting begin, or a request that expired before the UI
            // saw it, leaves any earlier contact alone.
            _ => {}
        }
        access
            .pointer_active
            .store(self.active(), Ordering::Release);
        result
    }
}

fn cancel_native(agent: &mut Agent, access: &Access, native_id: &str) {
    if agent.synchronized() {
        // Safety cleanup is not a replay. The adapter also enforces its own
        // expiry in case the agent or its main thread is no longer reachable.
        let _ = agent.call(
            "pointer_cancel",
            &json!({"pointer_id":native_id}),
            &access.run.generation,
            host::continuous() + 250,
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn link() -> (UnixStream, Arc<Link>) {
        let (client, socket) = UnixStream::pair().unwrap();
        (
            client,
            Arc::new(Link {
                socket,
                active: AtomicBool::new(false),
            }),
        )
    }

    #[test]
    fn keepalive_cannot_extend_the_total_contact_limit() {
        let mut contact = Contact {
            owner: Weak::new(),
            public_id: String::new(),
            native_id: String::new(),
            began: 1_000,
            last: 1_000,
        };
        assert!(!contact.expired(5_999));
        assert!(contact.expired(6_000));
        contact.last = 60_000;
        assert!(!contact.expired(60_999));
        assert!(contact.expired(61_000));
    }

    #[test]
    fn channel_loss_and_lease_expiry_cancel_only_the_matching_native_contact() {
        let launch: Request = serde_json::from_value(json!({
            "v":1,"id":"launch","cmd":"launch","auth":appsim::credential(),"args":{"name":"test"}
        }))
        .unwrap();
        let access = Access {
            run: Instance::new(
                &launch,
                "a".repeat(64),
                "org.example.test".into(),
                "Sample".into(),
            )
            .unwrap(),
            orientations: OnceLock::new(),
            jobs: mpsc::sync_channel(1).0,
            events: mpsc::sync_channel(1).0,
            stop: AtomicBool::new(false),
            pointer_active: AtomicBool::new(false),
            expires: AtomicU64::new(u64::MAX),
            video: UnixStream::pair().unwrap().0,
        };
        let (client, owner) = link();
        let (_other_client, other) = link();
        let id = appsim::pointer_id();
        let job = |link: &Arc<Link>, phase: &str| {
            let mut args = json!({"phase":phase, "pointer_id":id, "revision":2, "x":12, "y":21});
            if phase == "begin" {
                args["tap_count"] = 1.into();
            }
            Job {
                request: serde_json::from_value(json!({
                    "v":2,"id":"test","cmd":"pointer","auth":launch.auth,"instance":access.run.instance,
                    "generation":access.run.generation,"ticket":registry::random_id(),"args":args
                })).unwrap(),
                deadline: host::continuous() + 1000,
                response: mpsc::sync_channel(1).0,
                pointer: Some(Arc::downgrade(link)),
            }
        };
        // Simulate only the native peer. Extra dispatches consume the wrong
        // sequence, and a receipt must discard even a malicious payload echo.
        let (stream, mut peer) = UnixStream::pair().unwrap();
        peer.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
        wire::write(&mut peer, &json!({"pid":1,"version":2})).unwrap();
        for sequence in 1..=5 {
            let response = if sequence == 2 {
                json!({"sequence":sequence,"error":"conflict"})
            } else {
                json!({"sequence":sequence,"dispatched":true,"pointer_id":id,"x":12})
            };
            wire::write(&mut peer, &response).unwrap();
        }
        let mut agent = Agent::attach(stream, 1, agent::Features::default()).unwrap();
        let mut contacts = Contacts::default();
        let mut peer = BufReader::new(peer);
        let mut read = || wire::read::<Value>(&mut peer, wire::REQUEST_LIMIT).unwrap();
        let send = |contacts: &mut Contacts, agent: &mut Agent, job: Job| {
            contacts.call(agent, &access, &job, job.deadline)
        };
        let receipt = send(&mut contacts, &mut agent, job(&owner, "begin")).unwrap();
        assert_eq!(receipt, json!({"sequence":1,"dispatched":true}));
        let begin = read();
        assert_ne!(begin["pointer_id"], id);
        assert_eq!(
            send(&mut contacts, &mut agent, job(&other, "begin")),
            Err(Error("conflict"))
        );
        assert_eq!(read()["phase"], "begin");
        for phase in ["move", "end", "cancel"] {
            assert_eq!(
                send(&mut contacts, &mut agent, job(&other, phase)),
                Err(Error("invalid_request"))
            );
        }
        assert!(owner.active.load(Ordering::Acquire));
        assert!(!other.active.load(Ordering::Acquire));
        drop(client);
        // EOF may become visible on a later poll if a concurrent test is
        // spawning a process. Use the same polling interval as the supervisor.
        let end = Instant::now() + Duration::from_secs(1);
        loop {
            contacts.poll(&mut agent, &access);
            if !contacts.active() {
                break;
            }
            assert!(Instant::now() < end, "pointer stayed active after EOF");
            std::thread::sleep(Duration::from_millis(50));
        }
        let cleanup = read();
        assert_eq!(cleanup["cmd"], "pointer_cancel");
        assert_eq!(cleanup["pointer_id"], begin["pointer_id"]);
        assert_eq!(cleanup["readOnly"], false);
        assert!(cleanup.get("x").is_none());
        assert!(!owner.active.load(Ordering::Acquire));
        send(&mut contacts, &mut agent, job(&other, "begin")).unwrap();
        let replacement = read();
        assert_ne!(replacement["pointer_id"], begin["pointer_id"]);
        access.expires.store(0, Ordering::Release);
        contacts.poll(&mut agent, &access);
        let cleanup = read();
        assert_eq!(cleanup["cmd"], "pointer_cancel");
        assert_eq!(cleanup["pointer_id"], replacement["pointer_id"]);
        assert!(!contacts.active());
        assert!(!access.pointer_active.load(Ordering::Acquire));
    }
}
