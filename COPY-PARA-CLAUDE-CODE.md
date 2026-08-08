# El copy · para pegar en Claude Code

Tres copys. Uno para instalar, uno para arrancar un proyecto, uno para extender el
sistema. Pégalos tal cual.

---

# COPY 1 · Instalar y validar

> Descomprime `trueloop.zip` primero. Luego abre Claude Code **con tu perfil personal**
> y pega esto.

```
Voy a instalar TRUELOOP, un sistema de loops agénticos que ya viene construido y probado.
NO lo reescribas ni lo "mejores" sin preguntarme: ya pasó 47 pruebas y un end-to-end
completo. Tu trabajo es instalarlo bien en ESTA máquina y verificar que funciona aquí.

El paquete está en: <RUTA DONDE DESCOMPRIMISTE>

CONTEXTO IMPORTANTE DE MI MÁQUINA
- Windows. Tengo DOS perfiles de Claude Code: uno personal y uno de trabajo.
- Instala ÚNICAMENTE en el personal: %USERPROFILE%\.claude-personal
- Nunca toques el perfil de trabajo. Si algo apunta ahí, detente y avísame.

HAZ ESTO, EN ORDEN

1. Audita el entorno sin modificar nada:
   pwsh -File "<RUTA>\scripts\preflight.ps1" -Project .
   Enséñame la tabla. Si falta algo crítico, dime qué y para.

2. Valida el sistema (47 pruebas, cero tokens):
   pwsh -File "<RUTA>\scripts\selftest.ps1"
   Si algo falla, enséñame exactamente qué prueba y no sigas.

3. Instala en el perfil personal:
   pwsh -File "<RUTA>\scripts\install.ps1" -ConfigDir "$env:USERPROFILE\.claude-personal"
   Confirma que respaldó settings.json y que el merge fue aditivo.

4. Verifica la instalación: lista los skills y subagentes que quedaron instalados,
   y confirma que el perfil de trabajo NO fue tocado.

5. Enséñame en 6 líneas qué comandos tengo ahora y cómo abro Claude Code con
   el perfil correcto.

Al final dime honestamente: ¿qué de esto NO pudiste verificar en mi máquina y me
tocaría comprobar a mí en la primera corrida real?
```

---

# COPY 2 · Arrancar un proyecto

> Este es el que vas a usar todos los días. Ajusta el objetivo y el contexto.

```
/trueloop Construye el módulo de reservas con panel de administración

CONTEXTO
- Proyecto: <ruta del repo>
- Stack: <lenguaje / framework / base de datos>
- Ya existe: <lo que ya está construido>
- NO tocar: <archivos, módulos o servicios que no se pueden modificar>
- Fuera de alcance en esta corrida: <lo que explícitamente no entra>
- Riesgo: <toca datos reales? producción? credenciales? pagos?>

ANTES DE LANZAR NADA
Hazme todas las preguntas necesarias hasta estar más del 95% seguro de qué
construimos, con qué stack y cómo sabremos que está bien. Máximo 6 por tanda,
numeradas y con una opción por defecto para que pueda contestar rápido.

Después enséñame el resumen de lanzamiento — equipo, por qué cada agente,
Definition of Done, caps y nivel de riesgo — y espera mi GO antes de abrir paneles.

Si crees que este trabajo NO amerita un loop, dímelo y resuélvelo directo.
Prefiero eso a que abras cuatro terminales para un cambio de tres líneas.
```

**Mientras corre:**

```
/trueloop-status                     ¿cómo va?
/trueloop-say  el panel de admin va en español, no en inglés
/trueloop-council ¿cobramos por suscripción o por uso?
/trueloop-stop                       parar limpio con checkpoint
/trueloop-report                     handoff final
```

---

# COPY 3 · Extender el sistema

> Cuando quieras que TRUELOOP haga algo que hoy no hace.

```
Quiero extender TRUELOOP. Está instalado en:
%USERPROFILE%\.claude-personal\skills\trueloop

LO QUE QUIERO AGREGAR
<descríbelo>

ANTES DE ESCRIBIR CÓDIGO
1. Lee SKILL.md y references/protocol.md para entender el diseño actual.
2. Dime si esto ya se puede hacer con lo que existe. Si sí, enséñame cómo y no
   construyas nada.
3. Si de verdad hace falta código, dime qué archivos tocarías y por qué.

RESTRICCIONES QUE NO SE NEGOCIAN
- El loop vive FUERA del modelo. No metas lógica de iteración adentro de un prompt.
- El estado vive en disco. Nada crítico solo en contexto.
- El que construye nunca es el juez final de su propio trabajo.
- Ningún cap puede volverse infinito.
- Ninguna acción destructiva sin confirmación humana.
- Nada de este sistema toca mi perfil de trabajo.

DESPUÉS DE CAMBIAR ALGO
Corre pwsh -File scripts\selftest.ps1 y agrega una prueba nueva que cubra lo que
agregaste. Si el selftest baja de 47 pruebas pasando, lo rompiste.
```

---

# Copys de mentalidad (fuera de un loop)

Los 20 subagentes funcionan solos, en cualquier sesión:

```
Usa el subagente trueloop-security para auditar src/auth/ antes de que esto salga a producción.

Usa trueloop-devils-advocate contra este plan. Quiero el mejor argumento en contra.

Usa trueloop-cfo para estimar qué me va a costar esto al mes 1 y al mes 12.

Usa trueloop-simplifier sobre este repo. Dime qué borro hoy sin que se rompa nada.

Usa trueloop-cost-guardian y dime qué agente está gastando sin entregar.
```

---

# Modo manual · cuando no quieres scripts

```
/trueloop --manual <lo que quieres construir>
```

Te entrega tres prompts rellenos con el contexto real de tu proyecto — Planner, Builder
y QA — listos para pegar en tres terminales. Tú haces de loop.

En Windows Terminal: `Alt+Shift+D` divide el panel. Tres veces y tienes tu rejilla.

Es el modo correcto para entender el ciclo antes de automatizarlo. Cuando te canses
de ser tú la lavadora, quítale el `--manual`.
