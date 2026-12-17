# app/services/register/register_service.py
from app.models.user import User
from app.db.database import db
from werkzeug.security import generate_password_hash
from sqlalchemy.exc import IntegrityError
from sqlalchemy import text
from datetime import datetime
from sqlalchemy import text, func

import re

_EMAIL_RE = re.compile(r"^[^\s@]+@[^\s@]+\.[^\s@]+$")


def register_user(data):
    required = [
        'name', 'identification_type_id', 'identification_number',
        'phone', 'birthdate', 'password', 'email',
        'accept_terms', 'accept_data'
    ]

    # 1) Requeridos presentes
    missing = [k for k in required if k not in data]
    if missing:
        return {'ok': False, 'error': f'Faltan campos: {", ".join(missing)}'}, 400

    # 2) No vacíos (excepto booleanos)
    empty = [k for k in [
        'name','identification_type_id','identification_number',
        'phone','birthdate','password','email'
    ] if not str(data.get(k, '')).strip()]
    if empty:
        return {'ok': False, 'error': f'Campos vacíos: {", ".join(empty)}'}, 400

    # 3) Normalizar datos
    name = str(data['name']).strip()
    try:
        identification_type_id = int(data['identification_type_id'])
    except (TypeError, ValueError):
        return {'ok': False, 'error': 'Tipo de identificación inválido'}, 400
    identification_number = str(data['identification_number']).strip()
    phone = ''.join(ch for ch in str(data['phone']) if ch.isdigit())
    email = str(data['email']).strip().lower()
    birthdate = data['birthdate']                # ya parseado en la ruta
    raw_password = str(data['password'])

    # Validaciones del lado del servidor (no confiar solo en la app)
    if not (2 <= len(name) <= 100):
        return {'ok': False, 'error': 'El nombre debe tener entre 2 y 100 caracteres'}, 400
    if not (3 <= len(identification_number) <= 20):
        return {'ok': False, 'error': 'Número de identificación inválido'}, 400
    if not (7 <= len(phone) <= 15):
        return {'ok': False, 'error': 'Número de celular inválido'}, 400
    if len(email) > 255 or not _EMAIL_RE.match(email):
        return {'ok': False, 'error': 'Correo inválido'}, 400
    if not (8 <= len(raw_password) <= 128):
        return {'ok': False, 'error': 'La contraseña debe tener entre 8 y 128 caracteres'}, 400
    today = datetime.utcnow().date()
    if birthdate > today or birthdate.year < 1900:
        return {'ok': False, 'error': 'Fecha de nacimiento inválida'}, 400

    password_hash = generate_password_hash(raw_password)

    # Opcional: código de país
    country_code = (data.get('country_code') or '').strip() or None
    if country_code and not (
        country_code.startswith('+') and country_code[1:].isdigit() and 1 <= len(country_code[1:]) <= 4
    ):
        return {'ok': False, 'error': 'country_code inválido. Formato esperado +<1..4 dígitos>'}, 400

    consent_version = str(data.get('consent_version') or 'v1')[:20]

    # Timestamps solo si aceptó
    accept_terms = bool(data.get('accept_terms'))
    accept_data  = bool(data.get('accept_data'))
    if not (accept_terms and accept_data):
        return {'ok': False, 'error': 'Debes aceptar Términos y Tratamiento de Datos'}, 400

    accepted_terms_at = datetime.utcnow() if accept_terms else None
    accepted_data_at  = datetime.utcnow() if accept_data else None

    # Código de referido (opcional)
    _rc = str(data.get('referral_code') or '').strip()[:20]
    referral_code = _rc.upper() if _rc else None

    # 4) Unicidad
    phone_exists = db.session.query(User.id).filter(
        User.phone == phone, text('users.is_guest IS NOT TRUE')).first() is not None
    ident_exists = db.session.query(User.id).filter_by(identification_number=identification_number).first() is not None
    email_exists = db.session.query(User.id).filter_by(email=email).first() is not None
    if phone_exists or ident_exists or email_exists:
        msgs = []
        if phone_exists: msgs.append('teléfono ya registrado')
        if ident_exists: msgs.append('identificación ya registrada')
        if email_exists: msgs.append('correo ya registrado')
        return {'ok': False, 'error': '; '.join(msgs)}, 409

    try:
        # ---- transacción ----
        user = User(
            name=name,
            identification_type_id=identification_type_id,
            identification_number=identification_number,
            phone=phone,
            email=email,
            birthdate=birthdate,
            password_hash=password_hash,
            role_id=2,  # estándar

            # extras
            country_code=country_code,
            accepted_terms_at=accepted_terms_at,
            accepted_data_at=accepted_data_at,
            consent_version=consent_version,
        )

        db.session.add(user)
        db.session.flush()  # asegura user.id sin commitear

        # 5) Enlazar referido si llegó código
        if referral_code:
            # comparamos en MAYÚSCULAS en ambos lados
            referrer = db.session.query(User).filter(
                func.upper(User.public_code) == referral_code,
                text("users.is_guest IS NOT TRUE"),
            ).first()

            if not referrer:
                db.session.rollback()
                return {'ok': False, 'error': 'Código de referido inválido'}, 400

            if referrer.id == user.id:
                db.session.rollback()
                return {'ok': False, 'error': 'No puedes referirte a ti mismo'}, 400

            db.session.execute(text("""
                INSERT INTO referrals (
                    referrer_user_id, referred_user_id,
                    referral_code_used, status, created_at, updated_at
                )
                VALUES (
                    :referrer_id, :referred_id,
                    :code, 'registered', NOW(), NOW()
                )
                ON CONFLICT (referrer_user_id, referred_user_id)
                DO UPDATE SET
                    referral_code_used = EXCLUDED.referral_code_used,
                    status = 'registered',
                    updated_at = NOW();
            """), {
                'referrer_id': referrer.id,
                'referred_id': user.id,
                'code': referral_code,  # ya viene en MAYÚSCULAS
            })


        # 6) Confirmar
        db.session.commit()
        db.session.refresh(user)

        return {
            'ok': True,
            'message': 'Usuario registrado correctamente',
            'user_id': user.id,
            'public_code': user.public_code,
        }, 201

    except IntegrityError as e:
        db.session.rollback()

        # Mensaje por defecto
        msg = 'Teléfono, identificación o correo ya registrados'

        # Intentar leer el nombre de la constraint (Postgres/psycopg)
        try:
            orig = getattr(e, 'orig', None)
            diag = getattr(orig, 'diag', None)
            cname = getattr(diag, 'constraint_name', None) or ''
            cname = cname or str(orig)  # fallback a texto del error

            c = cname.lower()
            if 'public_code' in c:
                msg = 'Conflicto al generar código público, intenta de nuevo'
            elif 'phone' in c:
                msg = 'teléfono ya registrado'
            elif 'identification' in c or 'identification_number' in c:
                msg = 'identificación ya registrada'
            elif 'email' in c:
                msg = 'correo ya registrado'
        except Exception:
            pass

        return {'ok': False, 'error': msg}, 409

    except Exception:
        db.session.rollback()
        raise
