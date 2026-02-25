"""
TVARITAM.COM – Web Management Interface for Kamailio
Flask application: authentication, CRUD for all DB tables, live stats
"""

import os, re, subprocess, hashlib, datetime
from functools import wraps
from dotenv import load_dotenv

from flask import (Flask, render_template, request, redirect,
                   url_for, flash, session, jsonify, abort)
from flask_sqlalchemy import SQLAlchemy
from flask_login import (LoginManager, UserMixin, login_user,
                         logout_user, login_required, current_user)
from flask_wtf import FlaskForm
from flask_wtf.csrf import CSRFProtect
from wtforms import (StringField, PasswordField, IntegerField,
                     TextAreaField, SelectField, BooleanField)
from wtforms.validators import DataRequired, Email, Length, Optional, NumberRange
import pymysql

pymysql.install_as_MySQLdb()

# ── App bootstrap ─────────────────────────────────────────────
load_dotenv(os.path.join(os.path.dirname(__file__), ".env"))

app = Flask(__name__)
app.config.update(
    SECRET_KEY=os.environ["SECRET_KEY"],
    SQLALCHEMY_DATABASE_URI=(
        f"mysql+pymysql://{os.environ['DB_USER']}:{os.environ['DB_PASSWORD']}"
        f"@{os.environ.get('DB_HOST','localhost')}:{os.environ.get('DB_PORT','3306')}"
        f"/{os.environ['DB_NAME']}"
    ),
    SQLALCHEMY_TRACK_MODIFICATIONS=False,
    SQLALCHEMY_ENGINE_OPTIONS={"pool_pre_ping": True, "pool_recycle": 300},
    WTF_CSRF_TIME_LIMIT=3600,
)

db  = SQLAlchemy(app)
csrf = CSRFProtect(app)
lm  = LoginManager(app)
lm.login_view = "login"
lm.login_message_category = "warning"

APP_NAME   = "TVARITAM"
APP_TAGLINE = "SIP Infrastructure Platform"
ADMIN_PASS  = os.environ.get("ADMIN_PASSWORD", "tvaritam2024")

# ── Template globals ─────────────────────────────────────────
@app.context_processor
def inject_globals():
    return dict(app_name=APP_NAME, app_tagline=APP_TAGLINE,
                now=datetime.datetime.utcnow())

# ── Models ───────────────────────────────────────────────────
class Subscriber(db.Model):
    __tablename__ = "subscriber"
    id          = db.Column(db.Integer, primary_key=True)
    username    = db.Column(db.String(64), nullable=False)
    domain      = db.Column(db.String(128), nullable=False)
    password    = db.Column(db.String(25))
    email_address = db.Column(db.String(128))
    ha1         = db.Column(db.String(64))
    ha1b        = db.Column(db.String(64))
    rpid        = db.Column(db.String(128))
    __table_args__ = (db.UniqueConstraint("username","domain"),)

class Domain(db.Model):
    __tablename__ = "domain"
    id      = db.Column(db.Integer, primary_key=True)
    domain  = db.Column(db.String(128), nullable=False, unique=True)
    last_modified = db.Column(db.DateTime, default=datetime.datetime.utcnow)

class Dispatcher(db.Model):
    __tablename__ = "dispatcher"
    id          = db.Column(db.Integer, primary_key=True)
    setid       = db.Column(db.Integer, default=1)
    destination = db.Column(db.String(192), nullable=False)
    flags       = db.Column(db.Integer, default=0)
    priority    = db.Column(db.Integer, default=0)
    attrs       = db.Column(db.String(128))
    description = db.Column(db.String(64))

class Address(db.Model):
    __tablename__ = "address"
    id       = db.Column(db.Integer, primary_key=True)
    grp      = db.Column(db.Integer, default=1)
    ip_addr  = db.Column(db.String(50), nullable=False)
    mask     = db.Column(db.Integer, default=32)
    port     = db.Column(db.Integer, default=0)
    tag      = db.Column(db.String(64))

class Acc(db.Model):
    __tablename__ = "acc"
    id          = db.Column(db.Integer, primary_key=True)
    method      = db.Column(db.String(16))
    from_tag    = db.Column(db.String(128))
    to_tag      = db.Column(db.String(128))
    callid      = db.Column(db.String(255))
    sip_code    = db.Column(db.String(3))
    sip_reason  = db.Column(db.String(128))
    time        = db.Column(db.DateTime)
    src_ip      = db.Column(db.String(64))
    src_port    = db.Column(db.String(10))
    dst_ouser   = db.Column(db.String(64))
    dst_domain  = db.Column(db.String(128))

class Location(db.Model):
    __tablename__ = "location"
    id          = db.Column(db.Integer, primary_key=True)
    ruid        = db.Column(db.String(64))
    username    = db.Column(db.String(64))
    domain      = db.Column(db.String(128))
    contact     = db.Column(db.String(512))
    received    = db.Column(db.String(128))
    path        = db.Column(db.String(512))
    expires     = db.Column(db.DateTime)
    q           = db.Column(db.Float, default=1.0)
    callid      = db.Column(db.String(255))
    cseq        = db.Column(db.Integer)
    last_modified = db.Column(db.DateTime)
    flags       = db.Column(db.Integer)
    cflags      = db.Column(db.Integer)
    user_agent  = db.Column(db.String(255))
    socket      = db.Column(db.String(64))
    methods     = db.Column(db.Integer)

# ── Fake User for Flask-Login ────────────────────────────────
class AdminUser(UserMixin):
    id = 1
    username = "admin"

_admin_user = AdminUser()

@lm.user_loader
def load_user(uid):
    return _admin_user if str(uid) == "1" else None

# ── Helpers ──────────────────────────────────────────────────
def ha1_compute(user, domain, password):
    return hashlib.md5(f"{user}:{domain}:{password}".encode()).hexdigest()

def ha1b_compute(user, domain, password):
    return hashlib.md5(f"{user}@{domain}:{domain}:{password}".encode()).hexdigest()

def kamailio_cmd(cmd):
    """Run a kamctl / kamcmd command and return stdout."""
    try:
        r = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=5)
        return r.stdout.strip()
    except Exception as e:
        return str(e)

def paginate_query(query, page, per_page=25):
    return query.paginate(page=page, per_page=per_page, error_out=False)

# ── Forms ────────────────────────────────────────────────────
class LoginForm(FlaskForm):
    password = PasswordField("Password", validators=[DataRequired()])

class SubscriberForm(FlaskForm):
    username = StringField("Username", validators=[DataRequired(), Length(1,64)])
    domain   = StringField("Domain",   validators=[DataRequired(), Length(1,128)])
    password = PasswordField("Password", validators=[DataRequired(), Length(4,64)])
    email_address = StringField("Email", validators=[Optional(), Length(0,128)])
    rpid     = StringField("RPID",     validators=[Optional(), Length(0,128)])

class SubscriberEditForm(FlaskForm):
    password = PasswordField("New Password (leave blank to keep)", validators=[Optional(), Length(0,64)])
    email_address = StringField("Email", validators=[Optional(), Length(0,128)])
    rpid     = StringField("RPID",     validators=[Optional()])

class DomainForm(FlaskForm):
    domain = StringField("Domain", validators=[DataRequired(), Length(1,128)])

class DispatcherForm(FlaskForm):
    setid       = IntegerField("Set ID",      validators=[DataRequired(), NumberRange(1,999)])
    destination = StringField("Destination URI", validators=[DataRequired(), Length(1,192)])
    flags       = IntegerField("Flags",       validators=[Optional(), NumberRange(0)])
    priority    = IntegerField("Priority",    validators=[Optional(), NumberRange(0)])
    attrs       = StringField("Attributes",  validators=[Optional()])
    description = StringField("Description", validators=[Optional(), Length(0,64)])

class AddressForm(FlaskForm):
    grp     = IntegerField("Group", validators=[DataRequired(), NumberRange(1,999)])
    ip_addr = StringField("IP Address", validators=[DataRequired(), Length(7,50)])
    mask    = IntegerField("Mask",   validators=[Optional(), NumberRange(0,128)])
    port    = IntegerField("Port",   validators=[Optional(), NumberRange(0,65535)])
    tag     = StringField("Tag",    validators=[Optional(), Length(0,64)])

class SettingsForm(FlaskForm):
    new_password   = PasswordField("New Admin Password", validators=[Optional(), Length(0,128)])
    confirm_pass   = PasswordField("Confirm Password",   validators=[Optional()])

# ── Auth routes ──────────────────────────────────────────────
@app.route("/", methods=["GET"])
def index():
    if current_user.is_authenticated:
        return redirect(url_for("dashboard"))
    return redirect(url_for("login"))

@app.route("/login", methods=["GET","POST"])
def login():
    if current_user.is_authenticated:
        return redirect(url_for("dashboard"))
    form = LoginForm()
    if form.validate_on_submit():
        if form.password.data == ADMIN_PASS:
            login_user(_admin_user, remember=True)
            nxt = request.args.get("next") or url_for("dashboard")
            return redirect(nxt)
        flash("Invalid password.", "danger")
    return render_template("login.html", form=form)

@app.route("/logout")
@login_required
def logout():
    logout_user()
    flash("Logged out successfully.", "info")
    return redirect(url_for("login"))

# ── Dashboard ────────────────────────────────────────────────
@app.route("/dashboard")
@login_required
def dashboard():
    stats = {
        "subscribers": Subscriber.query.count(),
        "domains":     Domain.query.count(),
        "dispatchers": Dispatcher.query.count(),
        "acl_entries": Address.query.count(),
        "registrations": Location.query.count(),
        "cdr_today":   Acc.query.filter(
            Acc.time >= datetime.date.today()).count(),
    }
    # recent CDR
    recent_cdrs = Acc.query.order_by(Acc.time.desc()).limit(10).all()
    # Kamailio version
    kam_ver = kamailio_cmd("kamailio -v 2>&1 | head -1")
    return render_template("dashboard.html",
                           stats=stats, recent_cdrs=recent_cdrs,
                           kam_ver=kam_ver)

# ── Subscribers ──────────────────────────────────────────────
@app.route("/subscribers")
@login_required
def subscribers():
    page = request.args.get("page", 1, type=int)
    q    = request.args.get("q","").strip()
    query = Subscriber.query
    if q:
        like = f"%{q}%"
        query = query.filter(
            db.or_(Subscriber.username.like(like),
                   Subscriber.domain.like(like)))
    pager = paginate_query(query.order_by(Subscriber.username), page)
    return render_template("subscribers.html", pager=pager, q=q)

@app.route("/subscribers/add", methods=["GET","POST"])
@login_required
def subscriber_add():
    form = SubscriberForm()
    if form.validate_on_submit():
        sub = Subscriber(
            username=form.username.data,
            domain=form.domain.data,
            password=form.password.data,
            email_address=form.email_address.data,
            rpid=form.rpid.data,
            ha1=ha1_compute(form.username.data,
                            form.domain.data,
                            form.password.data),
            ha1b=ha1b_compute(form.username.data,
                              form.domain.data,
                              form.password.data),
        )
        try:
            db.session.add(sub)
            db.session.commit()
            flash(f"Subscriber {sub.username}@{sub.domain} created.", "success")
            return redirect(url_for("subscribers"))
        except Exception as e:
            db.session.rollback()
            flash(f"Error: {e}", "danger")
    return render_template("subscriber_form.html", form=form,
                           title="Add Subscriber", action="Add")

@app.route("/subscribers/<int:sid>/edit", methods=["GET","POST"])
@login_required
def subscriber_edit(sid):
    sub  = Subscriber.query.get_or_404(sid)
    form = SubscriberEditForm()
    if form.validate_on_submit():
        if form.password.data:
            sub.password = form.password.data
            sub.ha1  = ha1_compute(sub.username, sub.domain, form.password.data)
            sub.ha1b = ha1b_compute(sub.username, sub.domain, form.password.data)
        sub.email_address = form.email_address.data
        sub.rpid          = form.rpid.data
        db.session.commit()
        flash("Subscriber updated.", "success")
        return redirect(url_for("subscribers"))
    if request.method == "GET":
        form.email_address.data = sub.email_address
        form.rpid.data = sub.rpid
    return render_template("subscriber_form.html", form=form,
                           title="Edit Subscriber", action="Save",
                           sub=sub)

@app.route("/subscribers/<int:sid>/delete", methods=["POST"])
@login_required
def subscriber_delete(sid):
    sub = Subscriber.query.get_or_404(sid)
    db.session.delete(sub)
    db.session.commit()
    flash(f"Subscriber {sub.username}@{sub.domain} deleted.", "warning")
    return redirect(url_for("subscribers"))

# ── Domains ──────────────────────────────────────────────────
@app.route("/domains")
@login_required
def domains():
    page  = request.args.get("page", 1, type=int)
    pager = paginate_query(Domain.query.order_by(Domain.domain), page)
    return render_template("domains.html", pager=pager)

@app.route("/domains/add", methods=["GET","POST"])
@login_required
def domain_add():
    form = DomainForm()
    if form.validate_on_submit():
        d = Domain(domain=form.domain.data)
        try:
            db.session.add(d)
            db.session.commit()
            flash(f"Domain {d.domain} added.", "success")
            return redirect(url_for("domains"))
        except Exception as e:
            db.session.rollback()
            flash(f"Error: {e}", "danger")
    return render_template("domain_form.html", form=form,
                           title="Add Domain", action="Add")

@app.route("/domains/<int:did>/delete", methods=["POST"])
@login_required
def domain_delete(did):
    d = Domain.query.get_or_404(did)
    db.session.delete(d)
    db.session.commit()
    flash(f"Domain {d.domain} removed.", "warning")
    return redirect(url_for("domains"))

# ── Dispatcher ───────────────────────────────────────────────
@app.route("/dispatcher")
@login_required
def dispatcher():
    page  = request.args.get("page", 1, type=int)
    pager = paginate_query(
        Dispatcher.query.order_by(Dispatcher.setid, Dispatcher.id), page)
    return render_template("dispatcher.html", pager=pager)

@app.route("/dispatcher/add", methods=["GET","POST"])
@login_required
def dispatcher_add():
    form = DispatcherForm()
    if form.validate_on_submit():
        dest = Dispatcher(
            setid=form.setid.data,
            destination=form.destination.data,
            flags=form.flags.data or 0,
            priority=form.priority.data or 0,
            attrs=form.attrs.data,
            description=form.description.data,
        )
        try:
            db.session.add(dest)
            db.session.commit()
            kamailio_cmd("kamcmd dispatcher.reload")
            flash("Dispatcher entry added and reloaded.", "success")
            return redirect(url_for("dispatcher"))
        except Exception as e:
            db.session.rollback()
            flash(f"Error: {e}", "danger")
    return render_template("dispatcher_form.html", form=form,
                           title="Add Dispatcher Entry", action="Add")

@app.route("/dispatcher/<int:did>/delete", methods=["POST"])
@login_required
def dispatcher_delete(did):
    d = Dispatcher.query.get_or_404(did)
    db.session.delete(d)
    db.session.commit()
    kamailio_cmd("kamcmd dispatcher.reload")
    flash("Dispatcher entry removed.", "warning")
    return redirect(url_for("dispatcher"))

# ── ACL / Permissions ────────────────────────────────────────
@app.route("/permissions")
@login_required
def permissions():
    page  = request.args.get("page", 1, type=int)
    pager = paginate_query(
        Address.query.order_by(Address.grp, Address.ip_addr), page)
    return render_template("permissions.html", pager=pager)

@app.route("/permissions/add", methods=["GET","POST"])
@login_required
def permission_add():
    form = AddressForm()
    if form.validate_on_submit():
        addr = Address(
            grp=form.grp.data,
            ip_addr=form.ip_addr.data,
            mask=form.mask.data or 32,
            port=form.port.data or 0,
            tag=form.tag.data,
        )
        try:
            db.session.add(addr)
            db.session.commit()
            kamailio_cmd("kamcmd permissions.addressReload")
            flash("ACL entry added.", "success")
            return redirect(url_for("permissions"))
        except Exception as e:
            db.session.rollback()
            flash(f"Error: {e}", "danger")
    return render_template("permission_form.html", form=form,
                           title="Add ACL Entry", action="Add")

@app.route("/permissions/<int:aid>/delete", methods=["POST"])
@login_required
def permission_delete(aid):
    a = Address.query.get_or_404(aid)
    db.session.delete(a)
    db.session.commit()
    kamailio_cmd("kamcmd permissions.addressReload")
    flash("ACL entry removed.", "warning")
    return redirect(url_for("permissions"))

# ── CDR / Accounting ────────────────────────────────────────
@app.route("/cdr")
@login_required
def cdr():
    page = request.args.get("page", 1, type=int)
    date_from = request.args.get("date_from","")
    date_to   = request.args.get("date_to","")
    q         = request.args.get("q","").strip()
    query = Acc.query
    if date_from:
        query = query.filter(Acc.time >= date_from)
    if date_to:
        query = query.filter(Acc.time <= date_to + " 23:59:59")
    if q:
        like = f"%{q}%"
        query = query.filter(
            db.or_(Acc.callid.like(like), Acc.src_ip.like(like),
                   Acc.dst_ouser.like(like)))
    pager = paginate_query(query.order_by(Acc.time.desc()), page)
    return render_template("cdr.html", pager=pager,
                           date_from=date_from, date_to=date_to, q=q)

@app.route("/cdr/export")
@login_required
def cdr_export():
    rows = Acc.query.order_by(Acc.time.desc()).limit(10000).all()
    import io, csv
    output = io.StringIO()
    writer = csv.writer(output)
    writer.writerow(["ID","Method","CallID","SIP Code","SIP Reason",
                     "Src IP","Src Port","Dst User","Dst Domain","Time"])
    for r in rows:
        writer.writerow([r.id, r.method, r.callid, r.sip_code,
                         r.sip_reason, r.src_ip, r.src_port,
                         r.dst_ouser, r.dst_domain, r.time])
    from flask import Response
    return Response(
        output.getvalue(),
        mimetype="text/csv",
        headers={"Content-Disposition": "attachment;filename=tvaritam_cdr.csv"}
    )

# ── Registrations ────────────────────────────────────────────
@app.route("/registrations")
@login_required
def registrations():
    page  = request.args.get("page", 1, type=int)
    pager = paginate_query(
        Location.query.order_by(Location.username), page)
    return render_template("registrations.html", pager=pager)

# ── System ───────────────────────────────────────────────────
@app.route("/system")
@login_required
def system():
    kamailio_stats = kamailio_cmd(
        "kamcmd stats.get_statistics all 2>/dev/null | head -60")
    kam_status = kamailio_cmd("systemctl is-active kamailio")
    tvaritam_status = kamailio_cmd("systemctl is-active tvaritam")
    mysql_status = kamailio_cmd(
        "systemctl is-active mysql 2>/dev/null || systemctl is-active mariadb")
    uptime = kamailio_cmd("uptime -p")
    return render_template("system.html",
                           kamailio_stats=kamailio_stats,
                           kam_status=kam_status,
                           tvaritam_status=tvaritam_status,
                           mysql_status=mysql_status,
                           uptime=uptime)

@app.route("/system/restart/<svc>", methods=["POST"])
@login_required
def service_restart(svc):
    allowed = {"kamailio", "tvaritam", "nginx"}
    if svc not in allowed:
        abort(403)
    result = kamailio_cmd(f"systemctl restart {svc} 2>&1")
    flash(f"Service {svc} restarted. {result}", "info")
    return redirect(url_for("system"))

# ── Settings ─────────────────────────────────────────────────
@app.route("/settings", methods=["GET","POST"])
@login_required
def settings():
    global ADMIN_PASS
    form = SettingsForm()
    if form.validate_on_submit():
        if form.new_password.data:
            if form.new_password.data != form.confirm_pass.data:
                flash("Passwords do not match.", "danger")
            else:
                # persist to .env
                env_path = os.path.join(os.path.dirname(__file__), ".env")
                lines = open(env_path).readlines()
                with open(env_path, "w") as f:
                    for line in lines:
                        if line.startswith("ADMIN_PASSWORD="):
                            f.write(f"ADMIN_PASSWORD={form.new_password.data}\n")
                        else:
                            f.write(line)
                ADMIN_PASS = form.new_password.data
                flash("Admin password updated. Restart the service to apply.", "success")
    return render_template("settings.html", form=form)

# ── API endpoints (JSON) ─────────────────────────────────────
@app.route("/api/stats")
@login_required
def api_stats():
    return jsonify({
        "subscribers": Subscriber.query.count(),
        "domains":     Domain.query.count(),
        "dispatchers": Dispatcher.query.count(),
        "registrations": Location.query.count(),
        "cdr_today":   Acc.query.filter(
            Acc.time >= datetime.date.today()).count(),
    })

@app.route("/api/kamailio/stats")
@login_required
def api_kam_stats():
    raw = kamailio_cmd("kamcmd stats.get_statistics all 2>/dev/null")
    stats = {}
    for line in raw.splitlines():
        if ":" in line:
            k, _, v = line.partition(":")
            stats[k.strip()] = v.strip()
    return jsonify(stats)

# ── Error handlers ────────────────────────────────────────────
@app.errorhandler(404)
def not_found(e):
    return render_template("error.html", code=404,
                           message="Page not found"), 404

@app.errorhandler(403)
def forbidden(e):
    return render_template("error.html", code=403,
                           message="Access forbidden"), 403

@app.errorhandler(500)
def server_error(e):
    return render_template("error.html", code=500,
                           message="Internal server error"), 500

# ── Entry-point ───────────────────────────────────────────────
if __name__ == "__main__":
    with app.app_context():
        # Don't auto-create tables in production (use kamdbctl)
        pass
    app.run(host="127.0.0.1", port=5000, debug=False)
