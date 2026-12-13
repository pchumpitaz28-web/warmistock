import { createApp, loadConfig } from './app.js';

const config = loadConfig();
const { server } = createApp(config);
server.listen(config.port, () => console.log(JSON.stringify({ level: 'info', msg: `api escuchando en :${config.port}`, version: config.version })));

// Apagado ordenado: ECS envía SIGTERM antes de detener la tarea.
for (const sig of ['SIGTERM', 'SIGINT']) process.on(sig, () => server.close(() => process.exit(0)));
